#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2016
# Behavior tests for the single PreToolUse review (docs/pretool-check.md).
#
# bin/fm-pretool-check.sh replaces three hooks (arm, cd, primary-write) per
# action. The seatbelts keep owning every decision and their own suites prove
# them, so this suite copies the real entry beside STUB seatbelts that record
# each run, and proves which of them an action reaches: none for an action that
# cannot touch anything protected, only the arm seatbelt in a task worktree,
# all that apply in a primary, everything when the payload cannot be decoded,
# and the first deny passing through unchanged. It also runs the real
# seatbelts once to prove the deny shape end to end.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_git_identity fmtest fmtest@example.invalid
export FM_DIAGNOSTICS=0
TMP_ROOT=$(fm_test_tmproot fm-pretool-check)
RUNLOG="$TMP_ROOT/runs.log"
DIAGLOG="$TMP_ROOT/diag"
OUT="$TMP_ROOT/out"
ERR="$TMP_ROOT/err"
WATCH=fm-wat
WATCH="${WATCH}ch" # keeps this file itself free of the protected word

install_entry() {  # <dir> [real]
  local dir=$1 name
  mkdir -p "$dir/bin"
  for name in fm-pretool-check.sh fm-pretool-prefilter-lib.sh fm-diag.sh fm-hook-host-lib.sh fm-timeout-lib.sh; do
    cp "$ROOT/bin/$name" "$dir/bin/$name"
  done
  chmod +x "$dir/bin/fm-pretool-check.sh"
  : > "$dir/AGENTS.md"
  [ "${2:-}" != real ] || cp "$ROOT"/bin/fm-*policy.mjs "$dir/bin/"
  for name in arm cd primary-write; do
    if [ "${2:-}" = real ]; then
      cp "$ROOT/bin/fm-$name-pretool-check.sh" "$dir/bin/fm-$name-pretool-check.sh"
    else
      printf '#!/usr/bin/env bash\ncat >/dev/null\nprintf "%%s\\n" "%s" >> "$RUNLOG"\n[ "${STUB_DENY:-}" = "%s" ] && { echo "{\\"stub\\":\\"%s\\"}" >&2; exit 2; }\nexit 0\n' "$name" "$name" "$name" > "$dir/bin/fm-$name-pretool-check.sh"
    fi
    chmod +x "$dir/bin/fm-$name-pretool-check.sh"
  done
}

make_primary() {  # <dir>
  git init -q "$1"; git -C "$1" commit -q --allow-empty -m init
  install_entry "$1" "${2:-}"
}

make_worker() {  # <primary> <worktree>
  git -C "$1" worktree add -q -b "w$RANDOM" "$2" >/dev/null 2>&1 || fail "worktree fixture"
  rm -rf "${2:?}/bin"; install_entry "$2" "${3:-}"
}

# run <home> <payload> [env...]: sets RC, leaves RUNLOG with the seatbelts that ran.
run() {
  local home=$1 payload=$2
  shift 2
  : > "$RUNLOG"; : > "$OUT"; : > "$ERR"
  RC=0
  printf '%s' "$payload" | env RUNLOG="$RUNLOG" FM_DIAGNOSTICS_HOME="$DIAGLOG" \
    FM_PRETOOL_DIAG_LOCK_DIR="$home" "$@" "$home/bin/fm-pretool-check.sh" --claude > "$OUT" 2> "$ERR" || RC=$?
  RAN=$(paste -sd, "$RUNLOG")
}

expect() {  # <label> <expected seatbelts, comma list or empty>
  [ "$RC" -eq 0 ] || fail "$1: exit $RC: $(cat "$ERR")"
  [ "$RAN" = "$2" ] || fail "$1: ran [$RAN], expected [$2]"
}

bash_payload() { printf '{"session_id":"s","cwd":"/x","tool_name":"Bash","tool_input":{"command":"%s","description":"d"}}' "$1"; }
tool_payload() { printf '{"tool_name":"%s","tool_input":{"file_path":"/x/y"}}' "$1"; }

test_primary_runs_only_what_the_action_can_touch() {
  local home="$TMP_ROOT/primary"
  make_primary "$home"
  run "$home" "$(bash_payload 'ls -la')";                        expect "plain command" ''
  run "$home" "$(bash_payload 'ls \"a b\" | wc -l')";            expect "quoted pipeline" ''
  run "$home" "$(bash_payload 'cd projects/x')";                 expect "cd" 'cd'
  run "$home" "$(bash_payload "bin/$WATCH.sh")";            expect "watcher" 'arm'
  run "$home" "$(bash_payload 'echo x > f')";                    expect "redirect" 'primary-write'
  run "$home" "$(bash_payload "cd p && bin/$WATCH.sh")";    expect "cd and watcher" 'arm,cd'
  run "$home" "$(bash_payload "sed -i s/a/b/ f\\nbin/fm-wat\\\\\\nch-arm.sh")"; expect "escaped newline join" 'arm,primary-write'
  run "$home" "$(bash_payload 'ls')" FM_ROOT_OVERRIDE="$home";   expect "root override" ''
  run "$home" "$(tool_payload Read)";                            expect "Read" 'primary-write'
  run "$home" "$(tool_payload Edit)";                            expect "Edit" 'primary-write'
  run "$home" '{"tool_name":"apply_patch","tool_input":{"command":"*** Begin Patch\n cd x\n*** End Patch"}}'; expect "apply_patch" 'primary-write'
  run "$home" "$(tool_payload Grep)";                            expect "other tool" ''
  pass "a primary runs a seatbelt only for an action that can touch what it protects"
}

test_worker_worktree_skips_home_scoped_seatbelts() {
  local home="$TMP_ROOT/primary2" wt="$TMP_ROOT/worker"
  make_primary "$home"; make_worker "$home" "$wt"
  run "$wt" "$(bash_payload 'ls -la')";                         expect "worker plain command" ''
  run "$wt" "$(bash_payload 'cd projects/x && echo x > f')";    expect "worker cd and write are inert" ''
  run "$wt" "$(bash_payload "bash bin/$WATCH.sh")";             expect "worker watcher still reviewed" 'arm'
  run "$wt" "$(tool_payload Edit)";                             expect "worker Edit" ''
  run "$wt" '{"tool_name":"apply_patch","tool_input":{"command":"x"}}'; expect "worker apply_patch" ''
  printf 'sm-1\n' > "$wt/.fm-secondmate-home"
  run "$wt" "$(bash_payload 'cd x')";                           expect "marked secondmate home is a primary" 'cd'
  rm -f "$wt/.fm-secondmate-home"
  pass "a linked task worktree skips the cd and write seatbelts and still gets the arm seatbelt"
}

test_undecodable_payload_runs_everything() {
  local home="$TMP_ROOT/primary3" wt="$TMP_ROOT/worker3"
  make_primary "$home"; make_worker "$home" "$wt"
  run "$home" "$(bash_payload "bin/fm-wat\\u0063h.sh")";        expect "unicode escape" 'arm,cd,primary-write'
  run "$wt" "$(bash_payload "bin/fm-wat\\u0063h.sh")";          expect "unicode escape in worker" 'arm'
  run "$home" '{"cwd":"/x"}';                                   expect "no tool name" 'arm,cd,primary-write'
  run "$home" 'not json';                                       expect "not json" 'arm,cd,primary-write'
  run "$home" '';                                               expect "empty payload" ''
  pass "a payload the entry cannot decode runs every seatbelt that applies, as the three hooks did"
}

test_first_deny_passes_through() {
  local home="$TMP_ROOT/primary4"
  make_primary "$home"
  run "$home" "$(bash_payload "cd p && echo x > f && bin/$WATCH.sh")" STUB_DENY=cd
  [ "$RC" -eq 2 ] || fail "deny must exit 2, got $RC"
  [ "$RAN" = 'arm,cd' ] || fail "later seatbelts must not run after a deny: [$RAN]"
  [ ! -s "$OUT" ] && [ "$(cat "$ERR")" = '{"stub":"cd"}' ] || fail "deny output must pass through untouched: $(cat "$OUT") / $(cat "$ERR")"
  pass "the first deny exits 2 with the seatbelt's own stderr and stops the review"
}

test_one_diagnostic_record_per_action() {
  local home="$TMP_ROOT/primary5"
  make_primary "$home"
  rm -rf "$DIAGLOG"
  run "$home" "$(bash_payload 'cd x')" FM_DIAGNOSTICS=1
  wait_for_events "$DIAGLOG/firstmate/events.jsonl" operation.stage 2 || fail "missing pretool stages"
  jq -e -s '
    [.[] | select(.e == "hook.run")] as $hooks
    | ($hooks | length == 1 and .[0].hook == "pretool" and .[0].rc == 0)
      and ([.[] | select(.e == "operation.stage" and .operation == "pretool"
                         and .run == $hooks[0].run) | .stage] == ["seatbelts", "wake-context"])
  ' "$DIAGLOG/firstmate/events.jsonl" >/dev/null \
    || fail "one pretool run with both stages expected: $(cat "$DIAGLOG/firstmate/events.jsonl" 2>/dev/null)"
  pass "one pretool hook.run covers the seatbelt and wake-context stages"
}

test_diagnostic_clock_without_epochrealtime() {
  local home="$TMP_ROOT/no-epochrealtime" diag="$TMP_ROOT/no-epoch-diag" events
  make_primary "$home"
  RUNLOG="$RUNLOG" FM_DIAGNOSTICS=1 FM_DIAGNOSTICS_HOME="$diag" FM_PRETOOL_DIAG_LOCK_DIR="$home" bash -c '
    entry=$1; shift
    unset EPOCHREALTIME
    . "$entry"
  ' _ "$home/bin/fm-pretool-check.sh" <<< "$(bash_payload ls)" || fail "portable hook clock"
  events="$diag/firstmate/events.jsonl"
  wait_for_events "$events" operation.stage 2 || fail "portable clock did not record both stages"
  jq -e -s 'any(.[]; .e == "hook.run" and .rc == 0 and (.ms | type == "number"))' "$events" >/dev/null \
    || fail "portable clock did not record the tool decision"
  pass "the hook records its decision and stages when the shell has no EPOCHREALTIME"
}

test_real_seatbelts_deny_end_to_end() {
  local home="$TMP_ROOT/real" wt="$TMP_ROOT/realworker"
  make_primary "$home" real; make_worker "$home" "$wt" real
  run "$home" "$(bash_payload 'cd projects/x')" FM_ROOT_OVERRIDE="$home"
  [ "$RC" -eq 2 ] && grep -q persistent-cd "$ERR" && [ ! -s "$OUT" ] || fail "real cd deny through the entry: rc=$RC $(cat "$ERR")"
  run "$wt" "$(bash_payload "bash bin/$WATCH.sh &")"
  [ "$RC" -eq 2 ] && grep -q 'watcher-' "$ERR" && [ ! -s "$OUT" ] || fail "real arm deny in a worker: rc=$RC $(cat "$ERR")"
  run "$home" "$(bash_payload 'ls')" FM_ROOT_OVERRIDE="$home"
  expect "real allow" ''
  pass "the real seatbelts still deny through the single entry with a Claude-shaped deny"
}

test_due_relay_comes_before_pending_notices() {
  # The hook runs under a bash copy named codex that holds the lock, so the
  # real lock-ownership check sees this session as the owner.
  local home="$TMP_ROOT/relay-due" harness="$TMP_ROOT/relay-due-bin/codex" out
  make_primary "$home"
  cp -R "$ROOT/bin/." "$home/bin/"
  mkdir -p "$home/state" "${harness%/*}"
  cp "$(command -v bash)" "$harness"
  printf '1\t1\tcheck\tfixture\tpending\n' > "$home/state/.wake-queue"
  bash_payload ls > "$TMP_ROOT/relay-due-payload"
  # shellcheck disable=SC2016 # expanded by the harness copy
  out=$(cd "$home" && env FM_HOME="$home" FM_DIAGNOSTICS_HOME="$DIAGLOG" "$harness" -c '
    printf "%s\n" "$$" > state/.lock
    . bin/fm-watch.sh
    fm_primary_turn_record active
    fm_primary_active_turn_tick
    printf "%s\n500/800\n" "$$" > state/.relay-due
    bin/fm-pretool-check.sh --claude < "$1" || echo "rc=$?"
    echo ---
    printf "1\n500/800\n" > state/.relay-due
    bin/fm-pretool-check.sh --claude < "$1" || echo "rc=$?"
    echo ---
    printf "%s\n500/800\n" "$$" > state/.relay-due
    bin/fm-pretool-check.sh < "$1" || echo "rc=$?"' _ "$TMP_ROOT/relay-due-payload" 2>&1)
  case "${out%%---*}" in
    *'run the relay skill now, before any notice'*) ;;
    *) fail "a due relay did not come before the notices: $out" ;;
  esac
  # A Codex primary is relayed by its own Stop, so it is told to end the turn.
  case "${out##*---}" in
    *'relay skill'*|*rc=*) fail "a Codex primary was sent to a relay skill: $out" ;;
    *'end this turn now'*'relays this session automatically'*) ;;
    *) fail "a Codex primary was not told to end its turn for the automatic relay: $out" ;;
  esac
  out=${out%---*}
  case "${out#*---}" in
    *'relay skill'*|*rc=*) fail "another owner's due relay reached this session: $out" ;;
    *'pending notices'*) ;;
    *) fail "the notices were not reminded without a due relay: $out" ;;
  esac
  pass 'a due relay for the lock owner comes before its pending notices'
}

test_failed_codex_relay_uses_the_wake_path() {
  local home="$TMP_ROOT/relay-failed" harness="$TMP_ROOT/relay-failed-bin/codex" out
  make_primary "$home"
  cp -R "$ROOT/bin/." "$home/bin/"
  mkdir -p "$home/state" "$home/config" "${harness%/*}" "$home/user/codex"
  cp "$(command -v bash)" "$harness"
  printf '{}\n' > "$home/config/relay-lite.json"
  printf '%s\n' '#!/usr/bin/env bash' 'echo "relay: inspect the existing successor" >&2' 'exit 2' > "$home/relay-check"
  chmod +x "$home/relay-check"
  # shellcheck disable=SC2016 # expanded by the harness copy
  out=$(cd "$home" && env FM_HOME="$home" FM_DIAGNOSTICS_HOME="$DIAGLOG" CODEX_HOME="$home/user/codex" \
    FM_RELAY_CHECK="$home/relay-check" "$harness" -c '
      . bin/fm-watch.sh
      printf "%s\n" "$$" > state/.lock
      fm_primary_turn_record active
      printf "%s\n500/800\n" "$$" > state/.relay-due
      bin/fm-primary-relay-auto.sh codex <<< "{\"hook_event_name\":\"Stop\"}"
      fm_primary_active_turn_tick
      bin/fm-pretool-check.sh <<< "$1"
      fm_wake_delivery_snapshot main' _ "$(bash_payload ls)" 2>&1)
  case "$out" in
    *'end this turn now'*) fail "the due relay reminder hid the failed relay notice: $out" ;;
    *'pending notices'*'relay: inspect the existing successor'*) ;;
    *) fail "the owning primary could not read the failed relay notice: $out" ;;
  esac
  pass 'a failed Codex relay reaches the native wake manifest even when the relay is due'
}

test_wake_reminder_reads_current_queue_and_readiness() {
  local home="$TMP_ROOT/wake-reminder" tool_dir="$TMP_ROOT/wake-reminder-bin" out
  make_primary "$home"
  cp -R "$ROOT/bin/." "$home/bin/"
  mkdir -p "$home/state" "$tool_dir"
  cp "$(command -v bash)" "$tool_dir/codex"
  cat > "$tool_dir/cksum" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' cksum >> "$FM_HOME/checksums"
exec "$REAL_CKSUM" "$@"
EOF
  chmod +x "$tool_dir/cksum"
  bash_payload ls > "$home/payload"
  # The fixture's own harness process holds the real primary lock. Each call
  # launches a fresh hook just as the Codex registration does.
  out=$(cd "$home" && env FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DIAGNOSTICS=0 REAL_CKSUM="$(command -v cksum)" PATH="$tool_dir:$PATH" "$tool_dir/codex" -e -c '
      . bin/fm-watch.sh
      printf "%s\n" "$$" > state/.lock
      fm_primary_turn_record active
      remind() {
        local answer=""
        fm_primary_active_turn_tick
        bin/fm-pretool-check.sh < payload > hook-output
        IFS= read -r answer < hook-output || :
        case "$answer" in *"pending notices"*) echo pending ;; "") echo quiet ;; *) echo "unexpected: $answer" ;; esac
      }
      fm_wake_append check fixture-old "unacknowledged before the first read"
      remind
      remind
      printf "%s\n" 1 > state/.main-eligible-rows
      remind
      printf "%s\n" 1 1 blocked > state/.obligation-status-fixture
      fm_wake_append check obligation:status-fixture "new notice for a held task"
      printf "1\nfixture pause\n" > state/.pause-general
      remind
      rm -f state/.pause-general
      remind
      printf "%s\n" 1 2 > state/.main-eligible-rows
      # A claim can land in the same filesystem tick as the cached notice.
      touch -r state/.primary-wake-reminder state/.main-eligible-rows
      remind
      fm_wake_append check fixture-new "new notice after the last read"
      remind
      [ "$(fm_wake_rows_queued 1 2 3)" = "$(printf "%s\n" 1 2 3)" ]
    ' 2>&1) || fail "wake reminder fixture failed: $out"
  [ "$out" = "$(printf '%s\n' pending pending quiet quiet pending quiet pending)" ] \
    || fail "repeated reads, claims, resume and appends gave the wrong reminders: $out"
  [ ! -s "$home/checksums" ] || fail "repeated wake queries launched standalone checksums"
  pass 'fresh reminder reads preserve durable rows, claims, new notices and readiness without standalone checksums'
}

# A native receiver delivers queued rows when the turn ends, and a drain there
# only reports them pending, so its turn gets no "run the drain" context.
test_native_receiver_gets_no_drain_reminder() {
  local home="$TMP_ROOT/native-reminder" harness="$TMP_ROOT/native-reminder-bin/claude" out
  make_primary "$home"
  cp -R "$ROOT/bin/." "$home/bin/"
  mkdir -p "$home/state" "$home/.claude" "${harness%/*}"
  cp "$(command -v bash)" "$harness"
  bash_payload ls > "$home/payload"
  # shellcheck disable=SC2016 # expanded by the harness copy
  out=$(cd "$home" && env FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DIAGNOSTICS=0 "$harness" -e -c '
      . bin/fm-watch.sh
      printf "%s\n" "$$" > state/.lock
      fm_primary_turn_record active
      fm_wake_append check fixture-due "due notice"
      printf "%s\n" "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"bin/fm-claude-stop-autoarm.sh\"}]}]}}" \
        > .claude/settings.json
      fm_primary_active_turn_tick
      if [ -e state/.primary-wake-reminder ]; then echo reminded; else echo quiet; fi
      bin/fm-pretool-check.sh --claude < payload
      rm -f .claude/settings.json
      fm_primary_active_turn_tick
      if [ -e state/.primary-wake-reminder ]; then echo reminded; else echo quiet; fi
    ' 2>&1) || fail "native reminder fixture failed: $out"
  [ "$out" = "$(printf '%s\n' quiet reminded)" ] ||
    fail "a native receiver was told to drain, or the manual receiver was not: $out"
  pass 'only a primary without a native receiver is reminded to run the drain'
}

test_long_turn_marks_a_due_relay() {
  local home="$TMP_ROOT/relay-midturn" harness="$TMP_ROOT/relay-midturn-bin/codex" checker out
  make_primary "$home"
  cp -R "$ROOT/bin/." "$home/bin/"
  mkdir -p "$home/state" "$home/config" "${harness%/*}"
  cp "$(command -v bash)" "$harness"
  checker="$TMP_ROOT/relay-midturn-bin/relay-check"
  cat > "$checker" <<'CHECKER'
#!/usr/bin/env bash
[ "$1" = --json ] && jq -e '.transcript_path | endswith("/transcript")' >/dev/null || exit 1
printf 'run\n' >> "$2/checker.log"
printf '%s\n' '{"schema":"relay-lite.check.v1","role":"primary","state":"reached"}'
CHECKER
  chmod +x "$checker"
  bash_payload ls > "$home/payload"
  # shellcheck disable=SC2016 # expanded by the harness copy
  out=$(cd "$home" && env FM_HOME="$home" FM_RELAY_CHECK="$checker" FM_RELAY_MIDTURN_SECS=0 FM_DIAGNOSTICS_HOME="$DIAGLOG" "$harness" -e -c '
    . bin/fm-watch.sh
    printf "%s\n" "$$" > state/.lock
    printf "{}\n" > config/relay-lite.json
    printf "{\"transcript_path\":\"%s/transcript\"}\n" "$FM_HOME" | bin/fm-question-turn-reset.sh >/dev/null
    bin/fm-pretool-check.sh --claude < payload
    [ ! -e checker.log ]
    fm_primary_active_turn_tick
    wait
    bin/fm-pretool-check.sh --claude < payload
    fm_primary_active_turn_tick
    wait
    [ "$(wc -l < checker.log)" -eq 1 ]
    echo ---
    rm -f state/.primary-relay-input
    bin/fm-pretool-check.sh --claude < payload
  ' 2>&1) || fail "relay fixture failed: $out"
  case "${out%%---*}" in
    *'run the relay skill now, before any notice'*) ;;
    *) fail "a reached threshold did not reach the active turn: $out" ;;
  esac
  [ -z "${out##*---}" ] || fail "a stale relay reached a different turn: $out"
  pass 'watcher measures relay during a long turn and the hook consumes its current result'
}

test_wake_path_attribution_event() {
  # One pretool.wake event attributes the lock owner's reads to the hook
  # run without retained queue details or a change in the reply.
  local home="$TMP_ROOT/wake-trace" tool_dir="$TMP_ROOT/wake-trace-bin" diag="$TMP_ROOT/wake-trace-diag"
  local out quiet events rev i
  if [ -z "${EPOCHREALTIME:-}" ]; then
    pass "wake attribution requires a microsecond clock"
    return
  fi
  make_primary "$home"
  cp -R "$ROOT/bin/." "$home/bin/"
  mkdir -p "$home/state" "$home/config" "$tool_dir"
  cp "$(command -v bash)" "$tool_dir/codex"
  : > "$home/state/.wake-queue"
  for i in 1 2 3; do
    printf 'paused [key=pausa-capitan]: secretreason\n' > "$home/state/secrettask$i.status"
    printf '1\t%s\tcheck\tobligation:status-secrettask%s\tsecretpayload\n' "$i" "$i" >> "$home/state/.wake-queue"
  done
  printf '1\t4\tcheck\tsecretkey\tsecretpayload\n' >> "$home/state/.wake-queue"
  bash_payload 'echo secretcommand' > "$home/payload"
  # shellcheck disable=SC2016 # expanded by the harness copy
  out=$(cd "$home" && env FM_HOME="$home" FM_DIAGNOSTICS=1 FM_DIAGNOSTICS_HOME="$diag" \
    FM_PRETOOL_DIAG_LOCK_DIR="$home" "$tool_dir/codex" -c '
    . bin/fm-watch.sh
    printf "%s\n" "$$" > state/.lock
    fm_primary_turn_record active
    fm_primary_active_turn_tick
    bin/fm-pretool-check.sh < payload || echo "rc=$?"
    FM_DIAGNOSTICS=0 bin/fm-pretool-check.sh < payload || echo "rc=$?"
    printf "x\n" > state/.lock
    FM_PRETOOL_DIAG_LOCK_DIR="$FM_HOME/state" bin/fm-pretool-check.sh < payload || echo "rc=$?"' 2>&1)
  quiet=$(printf '%s\n' "$out" | grep -c 'pending notices')
  [ "$quiet" = 2 ] && [ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 2 ] \
    || fail "the traced and untraced owner must get the same reminder and the non-owner none: $out"
  events="$diag/firstmate/events.jsonl"
  wait_for_events "$events" pretool.wake 2 || fail "missing wake attribution events"
  rev=$(git -C "$home" rev-parse HEAD | cut -c1-12)
  jq -e -s --arg rev "$rev" '
    [.[] | select(.e == "pretool.wake")] as $w
    | [.[] | select(.e == "hook.run")] as $h
    | ($w | sort_by(.result == "not-owner")) as $w
    | ($w | length) == 2 and ($h | length) == 2
    and ([$w[].run] | sort) == ([$h[].run] | sort)
    and $w[0].result == "pending" and $w[0].rev == $rev and $w[0].belts == "none"
    and all($w[0] | .ms, .owner_ms, .relay_ms, .elig_ms, .obs_us; type == "number")
    and ($w[0] | .owner_ms + .relay_ms + .elig_ms) <= $w[0].ms
    and ($w[0] | has("visited") or has("checker") | not)
    and ([.[] | select(.e == "operation.stage" and .stage == "wake-context" and .run == $w[0].run) | .ms][0] >= $w[0].ms)
    and $w[1].result == "not-owner" and ($w[1] | has("relay_ms") | not)
  ' "$events" >/dev/null || fail "pretool.wake did not attribute the wake path: $(cat "$events")"
  if grep -E 'secret|payload|/' "$events" >/dev/null; then fail "a private value reached the diagnostic log: $(cat "$events")"; fi
  pass 'one pretool.wake event attributes the owner wake path to its hook run without private text or a changed reminder'
}

wait_for_events() {  # <log> <event> <count>
  local attempt
  for ((attempt=0; attempt<200; attempt++)); do
    if jq -e -s --arg event "$2" --argjson count "$3" \
      '[.[] | select(.e == $event)] | length >= $count' "$1" >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.1
  done
  return 1
}

test_wake_path_categories_are_closed() (
  if [ -z "${EPOCHREALTIME:-}" ]; then
    pass "wake classification timing requires a microsecond clock"
    exit 0
  fi
  local_home="$TMP_ROOT/wake-categories"
  mkdir -p "$local_home/state"
  FM_HOME=$local_home FM_STATE_OVERRIDE=$local_home/state
  # shellcheck source=bin/fm-wake-lib.sh
  . "$ROOT/bin/fm-wake-lib.sh"
  _FM_WAKE_TRACE=1
  while read -r kind key expected; do
    printf '1\t1\t%s\t%s\tprivatepayload\n' "$kind" "$key" > "$FM_WAKE_QUEUE"
    fm_wake_main_pending_reminder_to pending "$STATE/.main-eligible-rows"
    case "$pending" in 0|1) ;; *) fail "the reminder did not report eligibility" ;; esac
    [ "$FM_WAKE_TRACE_VISITED" = 1 ] || fail "the reminder did not classify the fixture row"
    [ "$FM_WAKE_TRACE_SLOW_KIND" = "$expected" ] || fail "expected closed category $expected"
  done <<'EOF'
check privateprefix:privatekey check
check obligation:privateobligation-privatekey obligation
check obligation:status-privatekey obligation
check procevent:remote-reply-privatekey:1 procevent-remote-reply
check future-hold-privatekey future-hold
privatekind privatekey other
stale privatekey stale
EOF
  pass "wake classification uses fixed labels for private check keys, obligations and ordinary kinds"
)

test_diagnostic_failure_preserves_the_tool_and_wake_flow() {
  local home="$TMP_ROOT/diag-faults" tool_dir="$TMP_ROOT/diag-faults-bin"
  local mode diag baseline='' out enabled hook_path attempt
  make_primary "$home" real
  cp -R "$ROOT/bin/." "$home/bin/"
  mkdir -p "$home/config" "$tool_dir"
  cp "$(command -v bash)" "$tool_dir/codex"
  cat > "$tool_dir/git" <<'EOF'
#!/usr/bin/env bash
if [ "$#" -eq 5 ] && [ "$1" = -C ] && [ "$2" = "$FM_HOME" ] && [ "$3" = rev-parse ] && [ "$4" = --verify ] && [ "$5" = HEAD ]; then
  printf '%s\n' "$$" > "$FM_HOME/revision-started"
  IFS= read -r _ < "$FM_HOME/revision-block"
fi
exec "$REAL_GIT" "$@"
EOF
  chmod +x "$tool_dir/git"
  bash_payload ls > "$home/allow"
  bash_payload 'cd projects/x' > "$home/deny"
  cat > "$home/flow" <<'EOF'
. "$1/tests/lib.sh"
ROOT=$FM_HOME
. bin/fm-watch.sh
. bin/fm-timeout-lib.sh
printf '%s\n' "$$" > "$STATE/.lock"
fm_primary_turn_record active
printf '%s\t1\tcheck\tfixture-old\told notice\n' "$(date +%s)" > "$STATE/.wake-queue"
printf '1\n' > "$STATE/.wake-queue.seq"

hook() (
  local hook_path=$1
  shift
  PATH="$hook_path" fm_exec_timed 45 1 bin/fm-pretool-check.sh "$@"
)
rc=0
FM_PRETOOL_DIAG_LOCK_DIR="$STATE/deny" hook "$2" --claude < deny > reply 2> error || rc=$?
[ "$rc" -eq 2 ] && [ ! -s reply ] && grep -q persistent-cd error || exit 1
echo 'deny 2'

fm_wake_append check fixture-new "new notice"
fm_primary_active_turn_tick
hook "$2" < allow > reply 2> error
grep -q 'pending notices' reply && [ ! -s error ] || exit 1
echo 'allow 0 pending'

# Use the same diagnostic configuration for the real drain and ack.
bin/fm-wake-drain.sh > delivered 2> receipt
old=$(fm_test_wake_sequence_for_key delivered fixture-old)
new=$(fm_test_wake_sequence_for_key delivered fixture-new)
awk -F '\t' '$4 == "fixture-old" || $4 == "fixture-new" { print $2, $3, $4, $5 }' delivered
generation=$(fm_test_wake_generation receipt)
[ -n "$generation" ]
bin/fm-wake-drain.sh --ack "$old,$new" --recovery-generation "$generation" >/dev/null
[ ! -s "$STATE/.wake-queue" ] || exit 1
echo 'acknowledged'

hook "$2" < allow > reply 2> error
[ ! -s reply ] && [ ! -s error ] || exit 1
echo 'allow 0 quiet'
EOF
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$ROOT/bin/fm-timeout-lib.sh"
  set -- off unavailable failing
  [ -z "${EPOCHREALTIME:-}" ] || set -- "$@" stalled
  for mode do
    diag="$TMP_ROOT/diag-$mode"
    hook_path=$PATH
    case "$mode" in
      unavailable) printf 'not a directory\n' > "$diag" ;;
      failing) mkdir -p "$diag/firstmate/events.jsonl" ;;
      stalled)
        mkfifo "$home/revision-block" || fail "cannot block the diagnostic revision read"
        hook_path="$tool_dir:$PATH" ;;
    esac
    mkdir -p "$home/state-$mode/deny"
    enabled=1
    [ "$mode" != off ] || enabled=0
    if ! out=$(
      cd "$home" && FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_STATE_OVERRIDE="$home/state-$mode" \
        FM_DIAGNOSTICS="$enabled" FM_DIAGNOSTICS_HOME="$diag" FM_PRETOOL_DIAG_LOCK_DIR="$home/state-$mode" \
        REAL_GIT="$(command -v git)" \
        fm_exec_timed 180 1 "$tool_dir/codex" -e "$home/flow" "$ROOT" "$hook_path"
    ); then
      fail "native tool/reminder/drain/ack flow could not complete with diagnostics $mode: $out"
    fi
    if [ "$mode" = stalled ]; then
      for ((attempt=0; attempt<200; attempt++)); do
        [ ! -s "$home/revision-started" ] || break
        sleep 0.1
      done
      [ -s "$home/revision-started" ] || fail "the stalled diagnostic revision read was never invoked"
      wait_for_events "$diag/firstmate/events.jsonl" wake.ack 2 || fail "missing native wake acknowledgement events"
    fi
    if [ "$mode" = off ]; then
      baseline=$out
    else
      [ "$out" = "$baseline" ] || fail "diagnostics $mode changed the flow: $out"
    fi
  done
  pass "unavailable, failing and stalled hook diagnostics preserve deny, allow, reminders, delivery and acknowledgement"
}

test_stalled_diagnostic_reporter_bounds_a_burst() {
  local home="$TMP_ROOT/diag-burst"
  make_primary "$home"
  mkdir -p "$home/diag/firstmate"
  mkfifo "$home/diag/firstmate/events.jsonl" || fail "cannot stall the diagnostic sink"
  mv "$home/bin/fm-diag.sh" "$home/bin/fm-diag-real.sh"
  cat > "$home/bin/fm-diag.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s %s\n' "$$" "$PPID" >> "${0%/*}/../admitted"
exec "${0%/*}/fm-diag-real.sh" "$@"
EOF
  chmod +x "$home/bin/fm-diag.sh"
  FM_DIAGNOSTICS=1 FM_DIAGNOSTICS_HOME="$home/diag" FM_PRETOOL_DIAG_LOCK_DIR="$home" \
    python3 -I - "$home" <<'PY' || fail "stalled reporter burst or recovery"
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import subprocess
import sys
import time

home = Path(sys.argv[1])
admitted = home / "admitted"
sink = home / "diag/firstmate/events.jsonl"

def hook():
    result = subprocess.run([home / "bin/fm-pretool-check.sh"], input=b"",
                            capture_output=True, timeout=20)
    assert (result.returncode, result.stdout, result.stderr) == (0, b"", b""), result

def wait_for(condition):
    for _ in range(200):
        if condition():
            return True
        time.sleep(0.1)
    return False

def admitted_pids():
    return {pid for line in admitted.read_text().splitlines() for pid in line.split()}

def running_reporters():
    pids = admitted_pids()
    listing = subprocess.check_output(["ps", "-ax", "-o", "pid=,stat="], text=True)
    return {pid for pid, status in (line.split() for line in listing.splitlines())
            if pid in pids and not status.startswith("Z")}

hook()
assert wait_for(lambda: admitted.is_file() and len(admitted_pids()) == 2)
assert running_reporters(), "initial reporter exited before the burst"
with ThreadPoolExecutor(max_workers=12) as burst:
    list(burst.map(lambda _: hook(), range(12)))
assert wait_for(lambda: not running_reporters()), "reporter or watchdog survived the deadline"
starts = admitted.read_text().splitlines()
assert len(starts) == 1, f"expected one reporter admission across 13 hooks, got {len(starts)}"
sink.unlink()
hook()
assert wait_for(lambda: sink.is_file() and sink.stat().st_size > 0), "logging did not resume"
event = json.loads(sink.read_text())
assert event["e"] == "hook.run" and event["hook"] == "pretool" and event["rc"] == 0
assert wait_for(lambda: not running_reporters()), "reporter survived the recovery write"
assert len(admitted.read_text().splitlines()) == 2, "a dropped hook was queued"
print("13 hooks shared one admitted reporter, no survivors, and logging resumed")
PY
  pass "stalled PreToolUse diagnostics admit one reporter and resume after its deadline"
}

test_help_and_bad_argument() {
  "$ROOT/bin/fm-pretool-check.sh" --help 2>&1 | grep -q 'One PreToolUse review' || fail "--help text"
  if "$ROOT/bin/fm-pretool-check.sh" --bogus </dev/null >/dev/null 2>&1; then fail "unknown argument must fail"; fi
  pass "help prints the contract and an unknown argument is refused"
}

test_registrations_use_the_single_entry() {
  local n
  n=$(jq '[.hooks.PreToolUse[].hooks[].command | select(contains("fm-arm-pretool-check.sh") or contains("fm-cd-pretool-check.sh") or contains("fm-primary-write-pretool-check.sh"))] | length' "$ROOT/.claude/settings.json")
  [ "$n" = 0 ] || fail "Claude settings still register a separate seatbelt"
  n=$(jq '[.hooks.PreToolUse[].hooks[].command | select(contains("fm-arm-pretool-check.sh") or contains("fm-cd-pretool-check.sh") or contains("fm-primary-write-pretool-check.sh"))] | length' "$ROOT/.codex/hooks.json")
  [ "$n" = 0 ] || fail "Codex hooks still register a separate seatbelt"
  [ "$(jq '[.hooks.PreToolUse[] | select(.matcher == "Bash") | .hooks[]] | length' "$ROOT/.claude/settings.json")" = 1 ] || fail "Claude Bash must run exactly one review"
  [ "$(jq '[.hooks.PreToolUse[] | select(.matcher | test("Bash")) | .hooks[]] | length' "$ROOT/.codex/hooks.json")" = 1 ] || fail "Codex Bash must run exactly one review"
  pass "Claude and Codex register one review per Bash action instead of three"
}

test_multiline_action() {
  local home="$TMP_ROOT/primary-long" wt="$TMP_ROOT/worker-long" command data quotes
  make_primary "$home"
  make_worker "$home" "$wt"
  # Exercise the normal JSON envelope and real decision order without
  # executing anything from the input. Repeated quotes used to stall the
  # shell before a worker could reach its first check.
  quotes=$(python3 -c 'import json; print(json.dumps("echo \"example\"\n" * 840)[1:-1])')
  command="${quotes}cd project && echo text > file && bin/$WATCH.sh"
  data=$(bash_payload "$command")
  run "$home" "$data"; expect 'multiline action' 'arm,cd,primary-write'
  run "$wt" "$data"; expect 'multiline worker' 'arm'
  run "$home" "$data" STUB_DENY=cd
  [ "$RC" -eq 2 ] || fail 'large action lost the first refusal'
  [ "$RAN" = 'arm,cd' ] || fail 'large action reached another guard after refusal'
  run "$home" "$(bash_payload "$quotes")"; expect 'quoted read' ''
  run "$home" "$(bash_payload "${quotes}git status")"; expect 'write-shaped action after newline' 'primary-write'
  run "$home" "$(bash_payload "${quotes}fm-wat\\\\\\nch")"; expect 'joined watcher name' 'arm'
  run "$wt" "$(bash_payload "${quotes}\\u0077")"; expect 'large undecodable command in a worker' 'arm'
  run "$home" "${data%?}"; expect 'incomplete action' 'arm,cd,primary-write'
  run "$home" "{\"tool_name\":\"Bash\",${data#?}"; expect 'repeated tool key' 'arm,cd,primary-write'
  run "$home" "{\"tool_name\":\"apply_patch\",\"tool_input\":{\"command\":\"$command\"}}"
  expect 'large patch' 'primary-write'
  pass 'multiline payloads keep the original guard order, worker scope and first refusal'
}

if [ "${FM_TEST_ONLY:-}" = large-actions ]; then
  test_multiline_action
  test_primary_runs_only_what_the_action_can_touch
  test_worker_worktree_skips_home_scoped_seatbelts
  test_undecodable_payload_runs_everything
  test_first_deny_passes_through
  test_real_seatbelts_deny_end_to_end
  exit $?
fi

test_multiline_action
test_primary_runs_only_what_the_action_can_touch
test_due_relay_comes_before_pending_notices
test_failed_codex_relay_uses_the_wake_path
test_wake_reminder_reads_current_queue_and_readiness
test_native_receiver_gets_no_drain_reminder
test_long_turn_marks_a_due_relay
test_wake_path_categories_are_closed
test_diagnostic_failure_preserves_the_tool_and_wake_flow
test_stalled_diagnostic_reporter_bounds_a_burst
test_wake_path_attribution_event
test_worker_worktree_skips_home_scoped_seatbelts
test_undecodable_payload_runs_everything
test_first_deny_passes_through
test_one_diagnostic_record_per_action
test_diagnostic_clock_without_epochrealtime
test_real_seatbelts_deny_end_to_end
test_help_and_bad_argument
test_registrations_use_the_single_entry
