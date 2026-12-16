#!/usr/bin/env bash
# fm-control.sh: the agent lifecycle CONTROL plane.
#
# These tests pin the control plane's observable behavior hermetically - a
# stubbed session provider, no real agent - through the executable interface
# firstmate actually calls:
#   1. Adapter contract: every verified harness gets its own verified exit
#      command and interrupt key, delivered as bytes to the endpoint.
#   2. Backend capability: a backend that cannot deliver the harness's
#      interrupt key, and a backend with no recovery-grade agent-state
#      classifier, both refuse instead of acting blind.
#   3. Exact-id scoping: a window label, an explicit endpoint, an unknown id,
#      and a record bound to another task are all refused.
#   4. Verb allowlist: no arbitrary text, no raw keys, parked-only resume.
#   5. Lifecycle states: busy interrupts first, idle does not, already-stopped
#      is idempotent success, and an agent that does not stop fails closed.
#   6. Marker non-regression: a control command to a kind=secondmate task
#      carries NO from-firstmate marker and opens no pending-reply expectation,
#      while fm-send's marking of the same task is untouched.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-control-lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-marker-lib.sh"

CONTROL="$ROOT/bin/fm-control.sh"
SEND="$ROOT/bin/fm-send.sh"
TMP_ROOT=$(fm_test_tmproot fm-control)
trap 'fm_test_remove_tree "$TMP_ROOT"' EXIT

VERIFIED_HARNESSES="claude codex"

# The expectation table, written out independently of the implementation so a
# silent change to either side shows up here. The fourth field is the composer
# clear that must FOLLOW the interrupt key, empty for every adapter that leaves
# its composer empty on cancel.
verified_adapter_contract() {  # <harness> -> exit command, interrupt key, repeat, clear key
  case "$1" in
    claude) printf '/exit\tEscape\t1\t\n' ;;
    codex) printf '/quit\tEscape\t1\t\n' ;;
    *) return 1 ;;
  esac
}

# --- fake session provider --------------------------------------------------
#
# A tmux stub whose whole model is four files under $FM_FAKE_DIR:
#   command  the pane's foreground process name, which IS the agent-state
#            classifier's input (bin/backends/tmux.sh).
#   cwd      the pane's current path.
#   literal  every `send-keys -l` payload, one per line - exactly what was
#            typed into the composer.
#   keys     every named key send, one per line.
#   pane     optional capture-pane override, for an adapter whose busy verdict
#            is read from the rendered tail.
#   key-times  every named key with its wall-clock send time.
# Two transitions make it a lifecycle model rather than a recorder: a literal
# that is the harness's exit command flips `command` to a shell (the agent
# stopped), and a literal carrying a launch brief flips it to the value in
# `becomes` (a new agent came up). FM_FAKE_NEVER_DIES suppresses the first, so
# a stubborn agent can be tested too.
make_tmux_stub() {  # <dir> -> echoes fakebin dir
  local dir=$1 fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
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
    payload=${1:-}
    if [ "$literal" = 1 ]; then
      printf '%s\n' "$payload" >> "$D/literal"
      if [ -z "${FM_FAKE_NEVER_DIES:-}" ] \
         && { [ "$payload" = /exit ] || [ "$payload" = /quit ]; }; then
        printf 'zsh' > "$D/command"
      fi
      case "$payload" in
        *'encode launch-brief'* | *'Firstmate operational input waiting: read'*) cat "$D/becomes" > "$D/command" ;;
      esac
    else
      printf '%s\n' "$payload" >> "$D/keys"
      case "$payload" in
        Escape)
          if [ -f "$D/task-focus" ]; then
            cp "$D/task-focus" "$D/pane"
          elif [ -f "$D/escape-closes" ]; then
            rm -f "$D/pane" "$D/after-enter"
          fi
          ;;
        Up) [ ! -f "$D/task-focus" ] || rm -f "$D/pane" "$D/task-focus" ;;
      esac
      printf '%s %s\n' "$(perl -MTime::HiRes=time -e 'printf "%.3f", time')" "$payload" >> "$D/key-times"
      if [ -n "${FM_FAKE_INTERRUPT_STOPS_AGENT:-}" ] \
         && { [ "$payload" = Escape ] || [ "$payload" = C-c ]; }; then
        printf 'zsh' > "$D/command"
      fi
      if [ -n "${FM_FAKE_SECOND_CTRL_C_STOPS_AGENT:-}" ] && [ "$payload" = C-c ]; then
        if [ -e "$D/first-ctrl-c" ]; then
          printf 'zsh' > "$D/command"
        else
          : > "$D/first-ctrl-c"
        fi
      fi
    fi
    exit 0 ;;
  display-message)
    for a in "$@"; do
      case "$a" in
        *cursor_y*)
          printf '1\n'
          exit 0 ;;
        *pane_current_command*)
          if [ -f "$D/after-enter-state-delay" ] && grep -qx Enter "$D/keys"; then
            sleep "$(cat "$D/after-enter-state-delay")"
            printf 'read\n' >> "$D/after-enter-state-reads"
            if [ -f "$D/stop-on-state-read" ]; then printf 'zsh' > "$D/command"; fi
          fi
          cat "$D/command"; printf '\n'; exit 0 ;;
        *pane_current_path*) cat "$D/cwd"; printf '\n'; exit 0 ;;
      esac
    done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane)
    if [ -f "$D/after-enter" ] && [ -f "$D/keys" ] && grep -qx Enter "$D/keys"; then
      # after-enter-late holds how many captures after Enter still show the
      # ordinary pane, for a screen that renders after the submit has read it.
      late=0
      [ ! -f "$D/after-enter-late" ] || late=$(cat "$D/after-enter-late")
      if [ "$late" -gt 0 ]; then
        printf '%s' "$((late - 1))" > "$D/after-enter-late"
      else
        cat "$D/after-enter"
        exit 0
      fi
    fi
    if [ -f "$D/pane" ]; then cat "$D/pane"; else printf '╭────╮\n│    │\n╰────╯\n'; fi
    exit 0 ;;
  kill-window) : > "$D/windows"; exit 0 ;;
  list-windows)
    if [ -f "$D/windows" ]; then cat "$D/windows"; fi
    exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  cat > "$fb/sleep" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fb/sleep"
  printf '%s\n' "$fb"
}

# new_case <name> -> echoes a case dir holding home/, fake/, and fakebin.
new_case() {
  local dir="$TMP_ROOT/$1-$RANDOM"
  mkdir -p "$dir/home/state" "$dir/home/data" "$dir/fake"
  : > "$dir/fake/literal"
  : > "$dir/fake/keys"
  printf 'zsh' > "$dir/fake/command"
  printf 'claude' > "$dir/fake/becomes"
  make_tmux_stub "$dir" >/dev/null
  printf '%s\n' "$dir"
}

# add_task <case-dir> <id> <harness> [kind] [backend] [window]
# Builds the task's worktree (a real git worktree so the relaunch checkpoint
# has something to account for), its brief, and its state/<id>.meta.
add_task() {
  local dir=$1 id=$2 harness=$3 kind=${4:-ship} backend=${5:-tmux}
  local window=${6:-fmses:fm-$id}
  local home="$dir/home" proj="$dir/proj-$id" wt="$dir/wt-$id"
  fm_git_worktree "$proj" "$wt" "task-$id"
  mkdir -p "$home/data/$id"
  printf '# brief for %s\n' "$id" > "$home/data/$id/brief.md"
  {
    echo "window=$window"
    echo "endpoint_task_id=$id"
    echo "worktree=$wt"
    echo "project=$proj"
    echo "harness=$harness"
    echo "kind=$kind"
    echo "mode=no-mistakes"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    [ "$backend" = tmux ] || echo "backend=$backend"
  } > "$home/state/$id.meta"
  printf '%s\n' "fm-$id" > "$dir/fake/windows"
  printf '%s' "$wt" > "$dir/fake/cwd"
}

# run_control <case-dir> <args...>: run fm-control against the case's home with
# the stubbed provider on PATH. Echoes combined output; returns its exit code.
run_control() {
  local dir=$1; shift
  env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    FM_CONTROL_POLL=0.01 FM_CONTROL_SETTLE_WAIT=0.05 \
    FM_CONTROL_EXIT_WAIT=0.05 FM_CONTROL_LAUNCH_WAIT=0.05 \
    FM_FAKE_INTERRUPT_STOPS_AGENT="${FM_FAKE_INTERRUPT_STOPS_AGENT:-}" \
    FM_FAKE_SECOND_CTRL_C_STOPS_AGENT="${FM_FAKE_SECOND_CTRL_C_STOPS_AGENT:-}" \
    "$CONTROL" "$@" 2>&1
}

alive_as() {  # <case-dir> <command-name>
  printf '%s' "$2" > "$1/fake/command"
}

literals() {  # <case-dir>
  cat "$1/fake/literal"
}

# Every named key EXCEPT Enter, which is submission mechanics shared with every
# text send rather than a control-plane key.
keys_sent() {  # <case-dir>
  grep -v '^Enter$' "$1/fake/keys" || true
}

# --- 1. adapter contract across every verified harness -----------------------

test_exit_types_each_harness_verified_command() {
  local dir out rc harness expected key repeat clear
  for harness in $VERIFIED_HARNESSES; do
    dir=$(new_case "exit-$harness")
    add_task "$dir" t1 "$harness"
    case "$harness" in
      cursor) alive_as "$dir" cursor-agent ;;
      *) alive_as "$dir" "$harness" ;;
    esac
    out=$(run_control "$dir" t1 exit); rc=$?
    expect_code 0 "$rc" "exit on $harness should succeed"$'\n'"$out"
    IFS=$'\t' read -r expected key repeat clear <<< "$(verified_adapter_contract "$harness")"
    [ "$(literals "$dir")" = "$expected" ] \
      || fail "exit on $harness should type exactly '$expected', got: $(literals "$dir")"
    assert_contains "$out" "stopped t1 harness=$harness" "exit should report the stop for $harness"
  done
  pass "fm-control exit: every verified harness gets its own verified exit command"
}

test_codex_exit_samples_credits() {
  local dir mode
  for mode in exit unavailable; do
    dir=$(new_case "credits-$mode")
    add_task "$dir" t1 codex
    alive_as "$dir" codex
    env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
      FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=1 \
      python3 -B "$ROOT/tests/fixtures/codex-usage.py" t1 "$mode" "$CONTROL" t1 exit \
      || fail "Codex usage sampling failed during $mode"
    [ "$(literals "$dir")" = /quit ] || fail "telemetry must not prevent exit"
  done
  pass "Codex exit reads its own thread once and a missing reading cannot block shutdown"
}

# OpenCode's composer exit key changed between major lines: 1.x exits on the
# typed /exit, 2.x on a raw Ctrl-C. Spawn records the detected major in meta;
# fm-control must send the key the recorded version's TUI understands. The
# default adapter contract above (no opencode_version) already proves the
# version-agnostic /exit fallback; this locks both recorded branches.

# An OpenCode 2 TUI whose first Ctrl-C only clears leftover composer text stays
# alive; exit sends exactly one more Ctrl-C and then confirms the stop.
test_interrupt_sends_each_harness_verified_key() {
  local dir out rc harness expected key repeat clear got want
  for harness in $VERIFIED_HARNESSES; do
    dir=$(new_case "int-$harness")
    add_task "$dir" t1 "$harness"
    case "$harness" in
      cursor) alive_as "$dir" cursor-agent ;;
      *) alive_as "$dir" "$harness" ;;
    esac
    out=$(run_control "$dir" t1 interrupt); rc=$?
    expect_code 0 "$rc" "interrupt on $harness should succeed"$'\n'"$out"
    IFS=$'\t' read -r expected key repeat clear <<< "$(verified_adapter_contract "$harness")"
    want=$(for ((copy=0; copy<repeat; copy++)); do printf '%s\n' "$key"; done)
    [ -z "$clear" ] || want="$want"$'\n'"$clear"
    got=$(keys_sent "$dir")
    [ "$got" = "$want" ] \
      || fail "interrupt on $harness should send $repeat x $key${clear:+ then $clear}, got: $got"
    [ -z "$(literals "$dir")" ] \
      || fail "interrupt on $harness must type no text, got: $(literals "$dir")"
  done
  pass "fm-control interrupt: every verified harness gets its own verified key and repeat count"
}

test_harness_family_resolution() {
  local pair recorded want got
  for pair in claude:claude claude-latest:claude codex:codex codex-cli:codex \
      \
      codex-cli:codex; do
    recorded=${pair%%:*}
    want=${pair#*:}
    got=$(fm_control_harness_family "$recorded") \
      || fail "'$recorded' should resolve to the $want adapter"
    [ "$got" = "$want" ] || fail "'$recorded' should resolve to $want, got '$got'"
  done
  fm_control_harness_family someagent \
    && fail "an unrecognized launch command must not be guessed into an adapter family"
  fm_control_harness_family '' \
    && fail "an empty harness must not resolve to an adapter family"
  pass "fm-control-lib: a recorded harness resolves to its verified adapter without guessing"
}

test_prefixed_recorded_harness_reaches_each_control_verb() {
  local dir out rc
  dir=$(new_case prefixed-interrupt)
  add_task "$dir" t1 codex-cli
  alive_as "$dir" codex-cli
  out=$(run_control "$dir" t1 interrupt); rc=$?
  expect_code 0 "$rc" "interrupt should resolve a prefixed recorded harness"$'\n'"$out"
  [ "$(keys_sent "$dir")" = Escape ] \
    || fail "a Codex-prefixed task should receive grok's interrupt key"
  assert_contains "$out" "harness=codex" \
    "interrupt should report the verified adapter that supplied its mechanics"

  dir=$(new_case prefixed-exit)
  add_task "$dir" t1 codex-cli
  alive_as "$dir" codex-cli
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exit should resolve a prefixed recorded harness"$'\n'"$out"
  [ "$(literals "$dir")" = /quit ] \
    || fail "a Codex-prefixed task should receive grok's exit command"
  assert_contains "$out" "stopped t1 harness=codex" \
    "exit should report the verified adapter that supplied its mechanics"
  pass "fm-control: prefixed recorded harnesses reach interrupt and exit mechanics"
}

test_unverified_harness_is_refused() {
  local dir out rc
  dir=$(new_case unverified)
  add_task "$dir" t1 someagent
  alive_as "$dir" someagent
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "an unverified harness should refuse"
  assert_contains "$out" "no verified control mechanics" "refusal should name the missing verification"
  [ -z "$(literals "$dir")" ] || fail "an unverified harness must receive no bytes"
  pass "fm-control: a harness with no verified control mechanics is refused, not guessed at"
}

# --- 2. backend capability matrix -------------------------------------------

test_backend_key_capability_matrix() {
  local backend key
  for backend in tmux herdr; do
    for key in Escape Enter C-c C-u; do
      fm_control_backend_supports_key "$backend" "$key" \
        || fail "$backend should be able to deliver $key"
    done
  done
  pass "fm-control-lib: the backend key matrix matches each adapter's real send-key surface"
}

# A verified adapter is not automatically verified for every task kind, and the
# check has to sit on the pre-stop side of a relaunch, because
# discovering that only after the running agent was stopped would strand the
# secondmate with no agent at all.
test_harness_kind_capability() {
  local harness
  for harness in $VERIFIED_HARNESSES; do
    fm_control_harness_supports_kind "$harness" ship \
      || fail "$harness should be able to run a ship task"
    fm_control_harness_supports_kind "$harness" scout \
      || fail "$harness should be able to run a scout task"
  done
  for harness in claude codex; do
    fm_control_harness_supports_kind "$harness" secondmate \
      || fail "$harness should be able to run a secondmate"
  done
  fm_control_harness_supports_kind someagent ship \
    && fail "an unverified harness must not claim any kind"
  pass "fm-control-lib: adapter capability is per task kind, not per adapter alone"
}


test_state_verified_backends_are_exactly_tmux_and_herdr() {
  fm_control_backend_state_verified tmux || fail "tmux has a recovery-grade classifier"
  fm_control_backend_state_verified herdr || fail "herdr has a recovery-grade classifier"
  fm_control_backend_state_verified cmux \
    && fail "cmux has no recovery-grade classifier and must not claim one"
  pass "fm-control-lib: stop-proving verbs are gated on the backends that really classify agent state"
}

# --- 3. exact-id scoping ----------------------------------------------------

test_window_label_is_refused_with_the_exact_id() {
  local dir out rc
  dir=$(new_case label)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  out=$(run_control "$dir" fm-t1 exit); rc=$?
  expect_code 1 "$rc" "a window label should refuse"
  assert_contains "$out" "pass the exact task id 't1'" "the refusal should name the exact id"
  [ -z "$(literals "$dir")" ] || fail "a refused target must receive no bytes"
  pass "fm-control: a legacy window label is refused and the exact task id is named"
}

test_explicit_endpoint_is_refused() {
  local dir out rc
  dir=$(new_case endpoint)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  out=$(run_control "$dir" "fmses:fm-t1" exit); rc=$?
  expect_code 1 "$rc" "an explicit endpoint should refuse"
  assert_contains "$out" "exact task id only" "the refusal should name the exact-id rule"
  [ -z "$(literals "$dir")" ] || fail "a refused target must receive no bytes"
  pass "fm-control: an explicit backend endpoint is never a control target"
}

test_unknown_task_is_refused() {
  local dir out rc
  dir=$(new_case unknown)
  add_task "$dir" t1 claude
  out=$(run_control "$dir" t2 exit); rc=$?
  expect_code 1 "$rc" "an unknown task should refuse"
  assert_contains "$out" "no task 't2'" "the refusal should name the missing task"
  pass "fm-control: an unrecorded task id is refused"
}

test_record_bound_to_another_task_is_refused() {
  local dir out rc
  dir=$(new_case foreign)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  sed 's/^endpoint_task_id=t1$/endpoint_task_id=other/' "$dir/home/state/t1.meta" \
    > "$dir/home/state/t1.meta.tmp"
  mv "$dir/home/state/t1.meta.tmp" "$dir/home/state/t1.meta"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "a record bound to another task should refuse"
  assert_contains "$out" "belongs to task other" "the refusal should name the conflicting binding"
  [ -z "$(literals "$dir")" ] || fail "a foreign record must receive no bytes"
  pass "fm-control: a record whose endpoint identity names another task is refused"
}

# A remotely placed secondmate's agent runs on another host, so none of the
# postconditions this plane verifies could be read for it here. Endpoint
# validation would refuse the record anyway - `window=remote:<id>` can never
# match a local backend's shape - but it would blame malformed metadata for a
# correctly configured route, so the placement is named instead. Every verb
# refuses, and none of them reaches a local endpoint.
test_remote_secondmate_is_refused_by_placement() {
  local dir out rc verb
  for verb in interrupt exit relaunch; do
    dir=$(new_case "remote-$verb")
    add_task "$dir" t1 claude secondmate
    alive_as "$dir" claude
    {
      grep -v '^window=' "$dir/home/state/t1.meta"
      echo "window=remote:t1"
      echo "home=$dir/wt-t1"
      echo "remote_host=example.invalid"
      echo "remote_root=/srv/fm"
      echo "remote_backend=herdr"
      echo "remote_target=fm:pane-1"
    } > "$dir/home/state/t1.meta.tmp"
    mv "$dir/home/state/t1.meta.tmp" "$dir/home/state/t1.meta"
    if [ "$verb" = relaunch ]; then
      out=$(run_control "$dir" t1 "$verb" --note "x"); rc=$?
    else
      out=$(run_control "$dir" t1 "$verb"); rc=$?
    fi
    expect_code 1 "$rc" "$verb on a remotely placed secondmate should refuse"
    assert_contains "$out" "remotely placed secondmate on example.invalid" \
      "the $verb refusal should name the remote placement, not blame the record"
    assert_not_contains "$out" "malformed" \
      "a correctly configured remote route must not be reported as malformed"
    [ -z "$(literals "$dir")" ] && [ -z "$(keys_sent "$dir")" ] \
      || fail "$verb on a remote secondmate must reach no local endpoint"
  done
  pass "fm-control: a remotely placed secondmate is refused by placement, not by a metadata complaint"
}

hold_lifecycle_lock() {  # <lock-path>
  local lifecycle_lock_path=$1
  . "$ROOT/bin/fm-wake-lib.sh"
  fm_lock_try_acquire "$lifecycle_lock_path" || return 1
  sleep 30
}

test_interrupt_and_exit_lock_before_task_state_resolution() {
  local case_dir out rc verb lifecycle_lock_path holder i
  for verb in interrupt exit; do
    case_dir=$(new_case "locked-$verb")
    add_task "$case_dir" t1 claude
    alive_as "$case_dir" claude
    lifecycle_lock_path="$case_dir/home/state/.control-t1.lock"
    hold_lifecycle_lock "$lifecycle_lock_path" &
    holder=$!
    i=0
    while [ ! -e "$lifecycle_lock_path" ] && [ "$i" -lt 100 ]; do
      sleep 0.1
      i=$((i + 1))
    done
    [ -e "$lifecycle_lock_path" ] || fail "could not stage the lifecycle lock for $verb"
    sed 's/^endpoint_task_id=t1$/endpoint_task_id=other/' "$case_dir/home/state/t1.meta" \
      > "$case_dir/home/state/t1.meta.tmp"
    mv "$case_dir/home/state/t1.meta.tmp" "$case_dir/home/state/t1.meta"
    out=$(run_control "$case_dir" t1 "$verb"); rc=$?
    kill "$holder" 2>/dev/null || true
    wait "$holder" 2>/dev/null || true
    expect_code 1 "$rc" "$verb should refuse a held lifecycle lock"
    assert_contains "$out" "another lifecycle action is already running" \
      "$verb should serialize before reading mutable task state"
    [ -z "$(literals "$case_dir")" ] || fail "contended $verb must type no command"
    [ -z "$(keys_sent "$case_dir")" ] || fail "contended $verb must send no control key"
  done
  pass "fm-control: interrupt and exit lock before task-state resolution"
}

# --- 4. verb allowlist ------------------------------------------------------

test_verb_allowlist_is_closed() {
  local dir out rc
  dir=$(new_case verbs)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  out=$(run_control "$dir" t1 restart); rc=$?
  expect_code 2 "$rc" "an unknown verb should be a usage error"
  assert_contains "$out" "is not a control verb" "the refusal should say so"
  assert_contains "$out" "interrupt" "the refusal should list the allowed verbs"
  out=$(run_control "$dir" t1 --key); rc=$?
  expect_code 2 "$rc" "a raw key is not a control verb"
  out=$(run_control "$dir" t1 clear); rc=$?
  expect_code 2 "$rc" "clear is not a control verb"
  out=$(run_control "$dir" t1 "please stop what you are doing"); rc=$?
  expect_code 2 "$rc" "arbitrary text is not a control verb"
  [ -z "$(literals "$dir")" ] || fail "a refused verb must send nothing"
  [ -z "$(keys_sent "$dir")" ] || fail "a refused verb must send no keys"
  pass "fm-control: the verb list is closed - no raw keys, arbitrary text, or clear verb"
}

test_busy_resume_defers_before_admission() {
  local dir out rc lock
  dir=$(new_case resume)
  add_task "$dir" t1 claude
  lock="$dir/home/state/.control-t1.lock"
  mkdir "$lock"
  printf '%s\n' "$$" >"$lock/pid"
  printf 'park_phase=parked\n' >"$dir/home/state/t1.parked"
  out=$(run_control "$dir" t1 resume); rc=$?
  expect_code 75 "$rc" "a concurrent resume must defer before another admission: $out"
  assert_contains "$out" 'another lifecycle action owns the parked worker' 'missing contention verdict'
  assert_equals "$$" "$(cat "$lock/pid")" 'changed the active lock'
  [ -z "$(literals "$dir")" ] || fail 'sent input to the active transaction'
  grep -qx 'park_phase=parked' "$dir/home/state/t1.parked" || fail 'changed the active park receipt'
  pass 'resume recognizes a live lifecycle owner without waiting for or replacing its endpoint'
}

test_ordinary_resume_respects_codex_floor() {
  local dir now state out rc episode
  dir=$(new_case resume-quota)
  add_task "$dir" t1 codex
  state="$dir/home/state"
  printf 'paused: until 2099-01-01T00:00Z\n' > "$state/t1.status"
  out=$(run_control "$dir" t1 park) || fail "park ordinary worker: $out"
  cp "$state/t1.parked" "$dir/previous"
  mkdir -p "$state/t1.inbox"
  printf 'follow up\n' > "$state/t1.inbox/order.msg"
  now=$(date +%s)
  episode=$((now-100))
  printf '%s low 6 %s %s low\n' "$now" "$now" "$episode" > "$state/.codex-weekly-quota"
  printf '%s\nkeep_credits=100\n' "$episode" > "$state/.quota-floor-order"
  printf '%s 100\n' "$now" > "$state/.codex-credits"
  rc=0
  out=$(run_control "$dir" t1 resume) || rc=$?
  expect_code 75 "$rc" "ordinary resume crossed the weekly floor: $out"
  assert_contains "$out" 'Codex weekly' 'resume must explain the quota wait'
  cmp -s "$state/t1.parked" "$dir/previous" || fail 'quota wait changed the park receipt'
  [ "$(cat "$state/t1.inbox/order.msg")" = 'follow up' ] || fail 'quota wait consumed steering'
  [ ! -e "$state/t1.control-relaunch" ] || fail 'quota wait started a replacement transaction'
  printf '%s unknown - 0 %s low\n' "$now" "$episode" > "$state/.codex-weekly-quota"
  rc=0
  out=$(run_control "$dir" t1 resume) || rc=$?
  expect_code 75 "$rc" "an unavailable refresh abandoned a protected episode: $out"
  printf '%s low 6 %s %s low\n' "$now" "$now" "$episode" > "$state/.codex-weekly-quota"
  printf '%s 101\n' "$now" > "$state/.codex-credits"
  out=$(run_control "$dir" t1 resume) || :
  assert_contains "$out" 'replacement agent for t1 could not be launched' 'a valid reserve order did not reach the test launcher'
  dir=$(new_case relaunch-quota)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  printf '%s low 6 %s %s low\n' "$now" "$now" "$episode" > "$dir/home/state/.codex-weekly-quota"
  rc=0
  out=$(run_control "$dir" t1 relaunch --harness codex --note 'Change profile') || rc=$?
  expect_code 75 "$rc" "targeting Codex crossed the weekly floor: $out"
  [ -z "$(keys_sent "$dir")$(literals "$dir")" ] || fail 'the existing worker was interrupted'
  pass 'ordinary resumes and profile changes respect the weekly reserve before launch'
}

test_resume_requires_parking() {
  local dir out rc
  dir=$(new_case resume)
  add_task "$dir" t1 claude
  out=$(run_control "$dir" t1 resume); rc=$?
  expect_code 1 "$rc" "ordinary resume requires a parked task"
  assert_contains "$out" "not parked" "unparked tasks use ordinary recovery"
  [ -z "$(literals "$dir")" ] || fail "resume refusal typed into a live endpoint"
  pass "fm-control: resume refuses an unparked task"
}

test_park_declared_waits_preserves_work() {
  local dir out declaration head
  for declaration in 'done: ready in branch' 'needs-decision [key=choice]: choose' \
    'captain-held: awaiting answer' 'paused: until 2099-01-01T00:00Z'; do
    dir=$(new_case park)
    add_task "$dir" t1 claude
    printf '%s\n' "$declaration" > "$dir/home/state/t1.status"
    printf 'unsaved change\n' > "$dir/wt-t1/pending"
    head=$(git -C "$dir/wt-t1" rev-parse HEAD)
    out=$(run_control "$dir" t1 park) || fail "$out"
    assert_contains "$out" 'parked t1' 'declared wait closes its endpoint'
    [ ! -s "$dir/fake/windows" ] || fail 'park left its window open'
    [ "$(cat "$dir/wt-t1/pending")" = 'unsaved change' ] || fail 'park changed dirty work'
    [ "$(git -C "$dir/wt-t1" rev-parse HEAD)" = "$head" ] || fail 'park moved HEAD'
    grep -q '^park_phase=parked$' "$dir/home/state/t1.parked" || fail 'parking not recorded'
    python3 -B - "$ROOT/bin/fm-overseer-observations.py" "$dir/home/state/t1.parked" <<'PY' ||
from pathlib import Path
import runpy, sys
read_fields = runpy.run_path(sys.argv[1])['worker_fields']
receipt = read_fields(Path(sys.argv[2]), park_receipt=True)
assert receipt['park_phase'] == 'parked' and receipt['window']
PY
      fail 'inventory rejected the park record written by the controller'
    grep -qF "$declaration" "$dir/home/data/t1/park-note.md" || fail 'wait absent from progress note'
    out=$(FM_HOME="$dir/home" bash "$ROOT/bin/fm-crew-state.sh" t1 --json)
    assert_contains "$out" '"source":"parking"' 'parked has explicit provenance'
  done
  pass 'park: merge, decision, hold and dated pause preserve work and close only the endpoint'
}

test_park_dependency_and_blocker_preserves_work() {
  local dir harness declaration out
  for harness in claude codex; do
    for declaration in 'paused [key=review]: waiting [wait-task=review]' 'blocked [key=build]: waiting for the build owner'; do
      dir=$(new_case park-dependency)
      add_task "$dir" t1 "$harness"
      printf '%s\n' "$declaration" > "$dir/home/state/t1.status"
      out=$(run_control "$dir" t1 park) || fail "$out"
      [ ! -s "$dir/fake/windows" ] || fail "$harness worker endpoint remained open"
      grep -Fxq "park_wait=$declaration" "$dir/home/state/t1.parked" || fail 'wait not preserved'
      [ -d "$dir/wt-t1" ] || fail 'worker copy removed'
    done
  done
  pass 'dependency waits and declared blockers preserve work across adapters'
}

backlog_blocked_case() {  # <name> <worker>: t1 waits on an open blocker, t2 has none
  local dir
  dir=$(new_case "$1")
  mkdir -p "$dir/home/config"
  FM_HOME="$dir/home" bash "$ROOT/bin/fm-tasks-axi.sh" add call 'Captain call' --repo demo >/dev/null 2>&1 || fail 'fixture: add call'
  FM_HOME="$dir/home" bash "$ROOT/bin/fm-tasks-axi.sh" add t1 'Blocked worker' --repo demo --blocked-by call >/dev/null 2>&1 ||
    fail 'fixture: add t1'
  FM_HOME="$dir/home" bash "$ROOT/bin/fm-tasks-axi.sh" add t2 'Free worker' --repo demo >/dev/null 2>&1 || fail 'fixture: add t2'
  # The stub endpoint belongs to the named worker. Neither worker recorded a
  # status, as when its hooks never ran.
  add_task "$dir" "$2" codex
  rm -f -- "$dir/home/state/$2.status"
  printf '%s\n' "$dir"
}

test_manual_park_waits_on_backlog_blockers() {
  local dir out
  dir=$(backlog_blocked_case park-backlog-automatic t1)
  out=$(run_control "$dir" t1 park --when-idle) || :
  ! grep -qx 'park_cause=backlog-blocked' "$dir/home/state/t1.parked" 2>/dev/null ||
    fail "an automatic park used backlog blockers: $out"
  dir=$(backlog_blocked_case park-backlog t1)
  out=$(run_control "$dir" t1 park) || fail "$out"
  assert_contains "$out" 'parked t1' 'a manual park did not wait on open backlog blockers'
  grep -qx 'park_cause=backlog-blocked' "$dir/home/state/t1.parked" || fail 'backlog cause not recorded'
  grep -q '^park_wait=Open backlog blockers: call\. ' "$dir/home/state/t1.parked" || fail 'backlog blockers not recorded'
  [ ! -s "$dir/fake/windows" ] || fail 'blocked worker endpoint remained open'
  dir=$(backlog_blocked_case park-backlog-free t2)
  if out=$(run_control "$dir" t2 park); then fail 'parked a worker with neither a wait nor a backlog blocker'; fi
  assert_contains "$out" 'parking requires' 'a worker without a wait or blocker was not refused'
  pass 'a manual park of a worker without a wait waits on its open backlog blockers'
}

test_park_rejects_unrelated_resolution() {
  local dir harness out
  for harness in claude codex; do
    dir=$(new_case park-unrelated-resolution)
    add_task "$dir" t1 "$harness"
    printf '%s\n' 'working [key=assignment]: Apply the approved fix' 'resolved [key=unrelated]: Another wait resolved' \
      > "$dir/home/state/t1.status"
    if out=$(run_control "$dir" t1 park --when-idle); then fail "$harness parked an unfinished assignment"; fi
    assert_contains "$out" 'parking requires' 'the unrelated resolution should not authorize parking'
    [ ! -e "$dir/home/state/t1.parked" ] && [ -s "$dir/fake/windows" ] ||
      fail 'a refused park changed the endpoint or preservation record'
    [ -d "$dir/wt-t1" ] || fail 'a refused park lost the worker copy'
  done
  pass 'neither adapter parks an assignment on the resolution of another key'
}

test_automatic_park_keeps_a_deferred_relay_eligible() {
  local dir state data gen harness out rc
  for harness in claude codex; do
    dir=$(new_case deferred-relay)
    add_task "$dir" t1 "$harness"
    state=$dir/home/state
    data=$dir/home/data/t1
    gen=g1
    printf 'busy_gen=%s\nspawn_gen=launch-one\n' "$gen" >> "$state/t1.meta"
    printf 'process_scope=%s/t1:launch-one\n' "$(cd "$state" && pwd -P)" >> "$state/t1.meta"
    printf 'resolved [at=1000]: the comparison finished, continue the assignment\n' > "$state/t1.status"
    printf 'requested\n' > "$data/relay-request-$gen"
    printf 'unsaved\n' > "$dir/wt-t1/draft"
    rc=0
    out=$(run_control "$dir" t1 park --when-idle) || rc=$?
    expect_code 75 "$rc" "a request awaiting its handoff note still owns $harness: $out"
    printf 'Continue the second check.\n' > "$data/relay-note-$gen.md"
    rc=0
    out=$(run_control "$dir" t1 park --when-idle) || rc=$?
    expect_code 75 "$rc" "the first relay attempt still owns $harness: $out"
    printf 'deferred\n' > "$data/relay-deferred-$gen"
    rc=0
    out=$(run_control "$dir" t1 park --when-idle) || rc=$?
    expect_code 75 "$rc" "a deferred relay still owns the next turn on $harness: $out"
    [ ! -f "$state/t1.parked" ] && [ -s "$dir/fake/windows" ] && [ -s "$data/relay-note-$gen.md" ] &&
      [ "$(cat "$dir/wt-t1/draft")" = unsaved ] || fail 'automatic parking disturbed the handoff'
    printf 'busy_gen=next\n' >> "$state/t1.meta"
    : > "$data/relay-request-next"
    out=$(run_control "$dir" t1 park --when-idle) || fail "a retired relay held a later generation: $out"
    grep -qx 'park_phase=parked' "$state/t1.parked" || fail 'the later generation did not park'
  done
  pass 'a deferred relay survives idle parking without pinning later generations'
}

test_automatic_park_yields_to_a_new_turn() {
  local dir gen out rc=0
  dir=$(new_case park-new-turn)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  printf 'paused: waiting [wait-task=review]\n' > "$dir/home/state/t1.status"
  gen=$(bash "$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 --state idle --source claude-hook)
  printf 'busy_gen=%s\nspawn_gen=launch-one\n' "$gen" >> "$dir/home/state/t1.meta"
  bash "$ROOT/bin/fm-busy-event.sh" apply "$dir/home/state" t1 idle --gen "$gen" --source claude-hook --event Stop || fail 'initial idle event'
  cat > "$dir/fakebin/python3" <<'SH'
#!/usr/bin/env bash
if [[ "$1" == */fm-worker-processes.py ]] && [ "${2:-}" = park-safe ]; then
  bash "$FM_NEW_TURN_EVENT" apply "$FM_HOME/state" t1 busy --gen "$FM_NEW_TURN_GEN" --source claude-hook --event UserPromptSubmit
  exit $?
fi
exec "$FM_NEW_TURN_PYTHON" "$@"
SH
  chmod +x "$dir/fakebin/python3"
  out=$(FM_NEW_TURN_EVENT="$ROOT/bin/fm-busy-event.sh" FM_NEW_TURN_GEN="$gen" FM_NEW_TURN_PYTHON="$(command -v python3)" \
    run_control "$dir" t1 park --when-idle) || rc=$?
  expect_code 75 "$rc" "a new turn must defer automatic exit: $out"
  [ -z "$(literals "$dir")" ] && [ -z "$(keys_sent "$dir")" ] || fail 'automatic park interrupted the new turn'
  grep -Fxq 'park_phase=stopping' "$dir/home/state/t1.parked" || fail 'the checkpoint cannot be retried'
  pass 'automatic parking defers without sending a key when a turn starts during the checkpoint'
}

# A declared task job runs outside the worker and survives its relaunch, so
# its wait may park, beside other running jobs; a process wait or an
# undeclared pending job may not.
# An owned job also permits an automatic park after its status key closes.
test_automatic_park_accepts_a_declared_task_job() {
  local dir gen out state
  dir=$(new_case park-job)
  state="$dir/home/state"
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  printf 'paused: [wait-job=build] waiting for the lint job\n' > "$state/t1.status"
  gen=$(bash "$ROOT/bin/fm-busy-event.sh" arm "$state" t1 --state idle --source claude-hook)
  printf 'busy_gen=%s\n' "$gen" >> "$state/t1.meta"
  bash "$ROOT/bin/fm-busy-event.sh" apply "$state" t1 idle --gen "$gen" --source claude-hook --event Stop || fail 'initial idle event'
  mkdir -p "$state/t1.jobs"
  printf '{"state":"running","pid":%s}\n' "$$" > "$state/t1.jobs/build.json"
  out=$(run_control "$dir" t1 park --when-idle) || :
  case "$out" in *'owns a pending'*) fail "a declared task job kept its worker's pane: $out" ;; esac
  assert_contains "$out" 'active or unverified work' 'the declared job wait did not reach the process-scope check'
  rm -f -- "$state/t1.parked"
  # Another running job beside the declared wait survives the park too.
  printf '{"state":"running","pid":%s}\n' "$$" > "$state/t1.jobs/other.json"
  out=$(run_control "$dir" t1 park --when-idle) || :
  case "$out" in *'owns a pending'*) fail "a running job beside the declared wait kept the pane: $out" ;; esac
  assert_contains "$out" 'active or unverified work' 'the running job beside the wait did not reach the process-scope check'
  rm -f -- "$state/t1.parked"
  # A wait can name several jobs; the second name counts as declared.
  printf '{"state":"pending"}\n' > "$state/t1.jobs/queued.json"
  printf 'paused: [wait-job=build] [wait-job=queued] waiting for two jobs\n' > "$state/t1.status"
  out=$(run_control "$dir" t1 park --when-idle) || :
  case "$out" in *'owns a pending'*) fail "the second declared job was treated as undeclared: $out" ;; esac
  rm -f -- "$state/t1.parked" "$state/t1.jobs/queued.json"
  printf '{"state":"pending"}\n' > "$state/t1.jobs/other.json"
  printf 'paused: [wait-job=build] waiting for the lint job\n' > "$state/t1.status"
  if out=$(run_control "$dir" t1 park --when-idle); then fail 'parked beside an undeclared pending job'; fi
  assert_contains "$out" 'owns a pending job' 'an undeclared pending job did not keep the worker'
  rm -f -- "$state/t1.jobs/other.json" "$state/t1.jobs/queued.json" "$state/t1.parked"
  printf 'paused: [wait-pid=1] until 2099-01-01T00:00Z\n' > "$state/t1.status"
  if out=$(run_control "$dir" t1 park --when-idle); then fail 'parked a worker waiting on its own process'; fi
  assert_contains "$out" 'owns a pending process' 'a process wait did not keep the worker'
  printf '%s\n' 'working [key=assignment]: Validate the change' \
    'paused [key=relay]: [wait-job=build] Waiting for the build' \
    'resolved [key=relay]: Relay received' > "$state/t1.status"
  out=$(run_control "$dir" t1 park --when-idle) || :
  assert_contains "$out" 'active or unverified work' 'the closed-key job did not reach the locked process-scope check'
  if out=$(FM_PARK_WAIT_JOB='paused: [wait-own-jobs=other] Waiting for durable task jobs.' \
    run_control "$dir" t1 park --when-idle); then
    fail 'accepted a park proposal for a different job set'
  fi
  assert_contains "$out" 'durable job wait changed before parking' 'the controller accepted a stale proposal'
  # A pause on someone else's answer has no condition to watch, but an idle
  # worker observes nothing either: only a steer resumes it, through the inbox.
  rm -rf -- "$state/t1.jobs" "$state/t1.parked"
  printf 'paused [key=review]: waiting for the primary to review the result\n' > "$state/t1.status"
  if out=$(run_control "$dir" t1 park); then fail 'a manual park accepted a pause without a condition'; fi
  assert_contains "$out" 'parking requires' 'a manual park of an unconditioned pause was not refused'
  out=$(run_control "$dir" t1 park --when-idle) || :
  case "$out" in *'parking requires'*|*'unfinished assignment'*) fail "an idle worker's unconditioned pause kept its pane: $out" ;; esac
  assert_contains "$out" 'active or unverified work' 'the unconditioned pause did not reach the process-scope check'
  pass 'automatic parking accepts a declared task job wait or an idle unconditioned pause and refuses process waits and undeclared jobs'
}

test_reviewed_idle_park_skips_open_activities() {
  local dir gen out state python
  dir=$(new_case park-reviewed)
  state="$dir/home/state"
  python=$(command -v python3)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  printf 'working [key=old] [at=1]: started long ago\nresolved [key=step] [at=2]: the step is done\n' > "$state/t1.status"
  gen=$(bash "$ROOT/bin/fm-busy-event.sh" arm "$state" t1 --state idle --source claude-hook)
  printf 'busy_gen=%s\n' "$gen" >> "$state/t1.meta"
  bash "$ROOT/bin/fm-busy-event.sh" apply "$state" t1 idle --gen "$gen" --source claude-hook --event Stop || fail 'initial idle event'
  cat > "$dir/fakebin/python3" <<'SH'
#!/usr/bin/env bash
if [[ "$1" == */fm-worker-message.py ]] && [ "${2:-}" = idle-revision ]; then
  printf 'rev-1\n'
  exit 0
fi
exec "$FM_TEST_REAL_PYTHON" "$@"
SH
  chmod +x "$dir/fakebin/python3"
  if out=$(FM_TEST_REAL_PYTHON="$python" run_control "$dir" t1 park --when-idle); then fail 'parked open activities without a review'; fi
  assert_contains "$out" 'parking requires a result' 'unreviewed open activities did not keep the worker'
  printf 'rev-0\n' > "$state/.idle-reviewed-t1"
  if out=$(FM_PARK_REVIEWED_IDLE=rev-1 FM_TEST_REAL_PYTHON="$python" run_control "$dir" t1 park --when-idle); then
    fail 'parked on a review of another turn'
  fi
  assert_contains "$out" 'parking requires a result' 'a review of another turn released open activities'
  printf 'rev-1\n' > "$state/.idle-reviewed-t1"
  out=$(FM_PARK_REVIEWED_IDLE=rev-1 FM_TEST_REAL_PYTHON="$python" run_control "$dir" t1 park --when-idle) || :
  assert_contains "$out" 'active or unverified work' 'the reviewed idle turn did not reach the process-scope check'
  pass 'automatic parking releases open activities only for the reviewed idle turn'
}

test_incomplete_park_recovery_keeps_a_new_order() {
  local dir harness meta saved target wt out
  for harness in claude codex; do
    dir=$(new_case partial-park)
    add_task "$dir" t1 "$harness"
    alive_as "$dir" "$harness"
    meta="$dir/home/state/t1.meta"
    saved="$dir/home/state/t1.parked"
    target=$(sed -n 's/^window=//p' "$meta")
    wt=$(sed -n 's/^worktree=//p' "$meta")
    printf 'spawn_gen=worker-one\n' >> "$meta"
    mkdir -p "$dir/home/state/t1.inbox"
    printf 'one new order\n' > "$dir/home/state/t1.inbox/001.msg"
    printf 'park_phase=stopping\nspawn_gen=retired\nwindow=%s\nworktree=%s\n' "$target" "$wt" > "$saved"
    if out=$(run_control "$dir" t1 resume); then fail 'resumed an unrelated partial park'; fi
    [ -f "$saved" ] || fail 'stale parking proof was erased'
    printf 'park_phase=stopping\nspawn_gen=worker-one\nwindow=%s\nworktree=%s\n' "$target" "$wt" > "$saved"
    out=$(run_control "$dir" t1 resume) || fail "$out"
    assert_contains "$out" 'retained live worker t1' 'existing worker keeps the single order'
    [ ! -e "$saved" ] && [ -s "$dir/home/state/t1.inbox/001.msg" ] || fail 'partial park stranded or lost the order'
    [ -z "$(literals "$dir")" ] && [ -z "$(keys_sent "$dir")" ] || fail 'recovery typed into the live worker'
  done
  pass 'both adapters retain a new order on the same live generation after an interrupted park'
}

# shellcheck disable=SC2034,SC2329 # Globals and callbacks are consumed by the sourced lifecycle owner.
test_session_mechanics_preserve_declared_wait() {
  local dir declaration recorded
  for declaration in 'paused: until 2099-01-01T00:00Z' 'captain-held [key=route]: awaiting choice'; do
    dir=$(new_case mechanics-wait)
    add_task "$dir" t1 claude
    recorded="$declaration"$'\n''note: relay context'
    printf '%s\n' "$recorded" > "$dir/home/state/t1.status"
    (
      STATE="$dir/home/state"; DATA="$dir/home/data"; ID=t1; SCRIPT_DIR="$ROOT/bin"
      HARNESS_SET=1; NEW_HARNESS=codex; HARNESS=claude
      # shellcheck source=/dev/null # Production modules are linted separately.
      . "$ROOT/bin/fm-backend.sh"
      # shellcheck source=/dev/null # Production modules are linted separately.
      . "$ROOT/bin/fm-worker-parking-lib.sh"
      agent_state() { printf missing; }
      do_relaunch() { return 0; }
      die() { fail "$*"; }
      printf 'park_phase=parked\n' > "$STATE/t1.parked"
      mkdir -p "$DATA/t1"
      printf 'saved progress\n' > "$DATA/t1/park-note.md"
      do_resume || fail 'mechanical resume failed'
    ) || fail 'resume fixture failed'
    [ "$(cat "$dir/home/state/t1.status")" = "$recorded" ] || fail 'mechanical resume changed the status history'
    if [ "${declaration%%:*}" = paused ]; then
      printf 'busy_gen=relay\nsessions_file=%s\n' "$dir/home/data/t1/sessions.jsonl" >> "$dir/home/state/t1.meta"
      printf '{"status":"active","session":"fixture-session"}\n' > "$dir/home/data/t1/sessions.jsonl"
      PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
        python3 "$ROOT/bin/fm-worker-relay.py" "$dir/home" "$dir/home/state" t1 relay "$dir/checker" --request 99999999
      [ "$(cat "$dir/home/state/t1.status")" = "$recorded" ] || fail 'relay changed the status history'
      grep -F 'handoff requested' "$dir/home/state/t1.relay-result" >/dev/null || fail 'relay inbox request failed'
      [ -f "$dir/home/state/t1.inbox/001.msg" ] || fail 'relay did not reach its inbox'
    fi
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-classify-lib.sh"
    [ "$(status_declared_wait_line "$dir/home/state/t1.status")" = "$declaration" ] || fail 'the note hid the declared wait'
    FM_HOME="$dir/home" bash "$ROOT/bin/fm-task-status.sh" t1 working 'worker explicitly resumed' || fail 'worker could not resume'
    [ -z "$(status_declared_wait_line "$dir/home/state/t1.status")" ] || fail 'explicit worker progress retained old wait'
  done
  pass 'session restoration preserves pauses and holds; explicit worker intent resumes work'
}

test_park_under_general_pause_needs_no_date() {
  local dir out declaration
  for declaration in 'paused: waiting without a date' 'working: running tests'; do
    dir=$(new_case park-general-pause)
    add_task "$dir" t1 claude
    printf '%s\n' "$declaration" > "$dir/home/state/t1.status"
    printf '1\npausa del capitán\n' > "$dir/home/state/.pause-general"
    out=$(run_control "$dir" t1 park) || fail "$out"
    assert_contains "$out" 'parked t1' 'the general pause is the wait condition'
    [ ! -s "$dir/fake/windows" ] || fail 'general-pause park left its window open'
    grep -q '^park_cause=general-pause$' "$dir/home/state/t1.parked" || fail 'park did not record its cause'
  done
  pass 'park: a general pause parks any idle worker without a date or threshold'
}

test_automatic_park_checks_exempt_worker_wait() {
  local dir out
  dir=$(new_case exempt-wait)
  add_task "$dir" t1 claude
  printf 'working: continuing the authorized task\n' > "$dir/home/state/t1.status"
  printf '1\nfleet pause\nt1\n' > "$dir/home/state/.pause-general"
  if out=$(run_control "$dir" t1 park --when-idle); then fail 'automatic parking accepted an active exempt task'; fi
  assert_contains "$out" 'parking requires' 'exemption preserves active work'
  [ ! -f "$dir/home/state/t1.parked" ] && [ -s "$dir/fake/windows" ] || fail 'exempt endpoint changed'
  pass 'automatic parking rechecks the declared wait on an exempt worker'
}

test_pause_repairs_parked_record_with_live_process() (
  local dir task=t1 state data scope pid output
  dir=$(new_case pause-live-process)
  state=$dir/home/state; data=$dir/home/data/t1
  mkdir -p "$data/work/bin"
  touch "$data/work/bin/fm-test-run.sh"
  # This checkout cannot pass the host relaunch guard. Emergency shutdown
  # still preserves the worker's files so the checkout can be repaired later.
  mkdir "$data/work/.git"
  scope="$state/t1:test"
  printf 'worktree=%s\nproject=%s\nharness=claude\nkind=host\nwindow=fmses:fm-t1\nendpoint_task_id=t1\nspawn_gen=test\nprocess_scope=%s\n' "$data/work" "$data/work" "$scope" > "$state/t1.meta"
  printf '1\npilot\n' > "$state/.pause-general"
  printf 'park_phase=parked\npark_cause=general-pause\n' > "$state/t1.parked"
  printf 'fm-t1\n' > "$dir/fake/windows"
  alive_as "$dir" claude
  FM_WORKER_PROCESS_SCOPE="$scope" sleep 120 &
  pid=$!
  trap 'kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true' EXIT
  export FM_GENERAL_PAUSE_EPOCH=1
  printf 'working: continue from step two\n' > "$state/t1.status"
  output=$(run_control "$dir" "$task" park) || fail "$output"
  case "$output" in *"run(s) of this copy ($data/work)"*) ;; *) fail 'pause omitted cancellation for this worktree' ;; esac
  if kill -0 "$pid" 2>/dev/null; then fail 'park marker published while the scoped process still ran'; fi
  wait "$pid" 2>/dev/null || true
  trap - EXIT
  [ ! -s "$dir/fake/windows" ] || fail 'worker endpoint remained'
  [ -d "$data/work/.git" ] || fail 'pause modified the host checkout'
  grep -F 'continue from step two' "$data/park-note.md" >/dev/null || fail 'worker checkpoint missing on resume'
  pass 'a stale parked marker is reconciled with the process and worker checkpoint'
)

test_park_refuses_active_or_undated_wait() {
  local dir out declaration gen
  for declaration in 'working: running tests' 'paused: waiting without a date'; do
    dir=$(new_case park-refuse)
    add_task "$dir" t1 claude
    printf '%s\n' "$declaration" > "$dir/home/state/t1.status"
    if out=$(run_control "$dir" t1 park); then fail 'park accepted an ineligible wait'; fi
    [ -s "$dir/fake/windows" ] || fail 'refused park closed window'
    [ ! -f "$dir/home/state/t1.parked" ] || fail 'refused park wrote parking record'
  done
  dir=$(new_case park-busy)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  printf 'needs-decision: operation still running\n' > "$dir/home/state/t1.status"
  gen=$(bash "$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 --state busy --source claude-hook)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  if out=$(run_control "$dir" t1 park); then fail 'park stopped an active operation'; fi
  [ -z "$(literals "$dir")" ] || fail 'park interrupted an active operation'
  # An unwatched caller never stops a relaunch still holding its unsent seed.
  dir=$(new_case park-seed)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  printf 'paused: until 2099-01-01T00:00Z\n' > "$dir/home/state/t1.status"
  gen=$(bash "$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 --state busy --source fm-spawn)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  if out=$(run_control "$dir" t1 park --when-idle); then fail 'automatic park stopped an unconfirmed launch'; fi
  assert_contains "$out" 'not positively idle' 'unconfirmed launch is a retryable refusal'
  [ -z "$(literals "$dir")" ] || fail 'automatic park interrupted an unconfirmed launch'
  [ -s "$dir/fake/windows" ] || fail 'automatic park closed an unconfirmed launch'
  [ ! -f "$dir/home/state/t1.parked" ] || fail 'refused automatic park wrote parking record'
  bash "$ROOT/bin/fm-busy-event.sh" apply "$dir/home/state" t1 idle --gen "$gen" --source claude-hook --event Stop \
    || fail 'could not record the idle turn end'
  if out=$(run_control "$dir" t1 park --when-idle); then fail 'automatic park accepted an unverified process scope'; fi
  assert_contains "$out" 'active or unverified work' 'an idle turn alone cannot prove the scope is safe'
  dir=$(new_case park-unread)
  add_task "$dir" t1 claude
  printf 'done: ready\n' > "$dir/home/state/t1.status"
  mkdir "$dir/home/state/t1.inbox"
  printf 'pending answer\n' > "$dir/home/state/t1.inbox/001.msg"
  if out=$(run_control "$dir" t1 park); then fail 'park stranded an unread answer'; fi
  [ -s "$dir/fake/windows" ] || fail 'park closed a worker with unread steering'
  pass 'park: active work and undated pauses remain running'
}

# A changed policy selects the configured harness without asking the captain.
test_resume_changed_policy_opens_choice() {
  local dir out
  dir=$(new_case resume-policy)
  add_task "$dir" t1 claude
  printf 'model=\neffort=\n' >> "$dir/home/state/t1.meta"
  printf 'needs-decision: waiting for work\n' > "$dir/home/state/t1.status"
  run_control "$dir" t1 park >/dev/null || fail 'could not park policy fixture'
  mkdir -p "$dir/home/config" "$dir/home/data/t1"
  printf '{"rules":[{"category":"standard","use":{"harness":"codex","model":"gpt-test"}}],"default":{"harness":"claude"}}\n' > "$dir/home/config/crew-dispatch.json"
  printf 'Dispatch category: standard\nDispatch effort: high\n' > "$dir/home/data/t1/brief.md"
  out=$(run_control "$dir" t1 resume) || true
  [ ! -f "$dir/home/data/t1/captain-call.json" ] || fail 'policy change opened a captain choice'
  assert_contains "$out" 'replacement agent for t1 could not be launched' 'policy change must reach launch'
  [ -f "$dir/home/state/t1.parked" ] || fail 'failed launch lost parking record'
  assert_contains "$(cat "$dir/home/state/t1.control-relaunch")" 'to_model=gpt-test' 'category model must reach launch'
  assert_contains "$(cat "$dir/home/state/t1.control-relaunch")" 'to_effort=high' 'brief effort must reach launch'
  # A historical record with a known model and no effort can use a unique match.
  dir=$(new_case resume-array-policy)
  add_task "$dir" t1 claude
  printf 'model=model-b\neffort=\n' >> "$dir/home/state/t1.meta"
  printf 'needs-decision: waiting for work\n' > "$dir/home/state/t1.status"
  run_control "$dir" t1 park >/dev/null || fail 'could not park array-policy fixture'
  mkdir -p "$dir/home/config"
  printf '{"rules":[{"category":"critical","use":[{"harness":"codex","model":"model-a"},{"harness":"claude","model":"model-b","effort":"max"}]}],"default":{"harness":"claude"}}\n' > "$dir/home/config/crew-dispatch.json"
  printf 'Dispatch category: critical\n' > "$dir/home/data/t1/brief.md"
  out=$(run_control "$dir" t1 resume 2>&1) || true
  assert_not_contains "$out" 'resolve the current dispatch profile' 'a listed launch profile still needed a selection'
  assert_contains "$(cat "$dir/home/state/t1.control-relaunch" 2>/dev/null)" 'to_effort=max' 'the launched profile did not reach the resume'
  printf '{"rules":[{"category":"critical","use":[{"harness":"claude","model":"model-b","effort":"max"},{"harness":"claude","model":"model-b","effort":"low"}]}]}\n' > "$dir/home/config/crew-dispatch.json"
  rm -f "$dir/home/state/t1.control-relaunch"
  out=$(run_control "$dir" t1 resume) || true
  assert_contains "$out" 'resolve the current dispatch profile' 'an incomplete record cannot choose between efforts'
  [ ! -e "$dir/home/state/t1.control-relaunch" ] || fail 'ambiguous effort reached the launch transaction'
  printf '{"rules":[{"category":"critical","use":[{"harness":"codex","model":"model-a"},{"harness":"claude","model":"model-c"}]}],"default":{"harness":"claude"}}\n' > "$dir/home/config/crew-dispatch.json"
  rm -f "$dir/home/state/t1.control-relaunch"
  out=$(run_control "$dir" t1 resume 2>&1) || true
  assert_contains "$out" 'resolve the current dispatch profile' 'an unlisted launch profile chose for Firstmate'
  dir=$(new_case resume-mixed-policy)
  add_task "$dir" t1 codex
  mkdir -p "$dir/home/config"
  printf '{"rules":[{"when":"all","use":[{"harness":"claude"},{"harness":"pi"}]}]}' > "$dir/home/config/crew-dispatch.json"
  out=$(FM_HOME="$dir/home" SCRIPT_DIR="$ROOT/bin" HARNESS=codex bash -c '. "$SCRIPT_DIR/fm-worker-parking-lib.sh"; die() { echo "$*" >&2; exit 1; }; resume_policy_harness' 2>&1) || true
  assert_contains "$out" 'resolve the current dispatch profile' 'mixed policy without saved harness must remain unresolved'
  printf '{"rules":[{"when":"all","use":[{"harness":"codex"},{"harness":"claude"}]}]}' > "$dir/home/config/crew-dispatch.json"
  out=$(FM_HOME="$dir/home" SCRIPT_DIR="$ROOT/bin" HARNESS=codex bash -c '. "$SCRIPT_DIR/fm-worker-parking-lib.sh"; die() { echo "$*" >&2; exit 1; }; resume_policy_harness') || fail "$out"
  [ "$out" = codex ] || fail 'mixed policy must retain saved candidate'
  pass 'resume: changed usage policy proceeds without captain choice'
}

test_record_profile_for_next_resume() {
  local dir out state
  dir=$(new_case later-usage-profile)
  add_task "$dir" t1 claude
  state="$dir/home/state"
  printf 'spawn_gen=one\n' >> "$state/t1.meta"
  cp "$state/t1.meta" "$dir/before"
  printf 'pending\n' > "$state/t1.composer-dialog"
  if run_control "$dir" t1 resume --record-for stale --harness codex --model chosen --effort high; then
    fail 'a choice for a stale launch was accepted'
  fi
  if run_control "$dir" t1 resume --record-for one --harness codex; then
    fail 'an incomplete takeover profile was accepted'
  fi
  out=$(run_control "$dir" t1 resume --record-for one --harness codex --model chosen --effort high) ||
    fail "could not record the next profile: $out"
  cmp "$state/t1.meta" "$dir/before" || fail 'selecting the next profile mutated the current launch'
  [ "$(cat "$state/t1.composer-dialog")" = pending ] || fail 'recording a profile cleared a pending dialog'
  [ ! -e "$state/t1.parked" ] && [ ! -e "$state/t1.control-relaunch" ] ||
    fail 'a deferred choice performed lifecycle work'
  printf 'needs-decision: waiting for work\n' > "$state/t1.status"
  run_control "$dir" t1 park >/dev/null || fail 'could not park takeover fixture'
  out=$(run_control "$dir" t1 resume) || true
  assert_contains "$out" 'replacement agent for t1 could not be launched' 'the fixture must stop at the fake launcher'
  assert_contains "$(cat "$state/t1.control-relaunch")" 'to_harness=codex' 'resume ignored the chosen harness'
  assert_contains "$(cat "$state/t1.control-relaunch")" 'to_model=chosen' 'resume ignored the chosen model'
  assert_contains "$(cat "$state/t1.control-relaunch")" 'to_effort=high' 'resume ignored the chosen effort'
  [ -f "$state/t1.parked" ] || fail 'a failed takeover lost the park'

  dir=$(new_case stale-usage-profile)
  add_task "$dir" t1 claude
  state="$dir/home/state"
  printf 'spawn_gen=one\n' >> "$state/t1.meta"
  run_control "$dir" t1 resume --record-for one --harness codex --model chosen --effort high >/dev/null ||
    fail 'could not prepare the first generation'
  sed 's/^spawn_gen=one$/spawn_gen=two/' "$state/t1.meta" > "$dir/replaced"
  mv "$dir/replaced" "$state/t1.meta"
  printf 'needs-decision: waiting for work\n' > "$state/t1.status"
  run_control "$dir" t1 park >/dev/null || fail 'could not park the next generation'
  out=$(run_control "$dir" t1 resume) || true
  assert_contains "$(cat "$state/t1.control-relaunch")" 'to_harness=claude' 'a stale choice changed a different launch'
  pass 'one explicit resume choice preserves running work and belongs only to its original launch'
}

test_resume_refuses_damaged_saved_profiles() {
  local dir out state
  dir=$(new_case resume-invalid)
  add_task "$dir" t1 codex
  state="$dir/home/state"
  printf 'model=gpt-6.2-astra\neffort=unrecognized\nspawn_gen=original\n' >> "$state/t1.meta"
  printf 'needs-decision: waiting for work\n' > "$state/t1.status"
  run_control "$dir" t1 park >/dev/null || fail 'could not park invalid historical profile'
  mkdir -p "$state/t1.inbox"
  printf 'pending response\n' > "$state/t1.inbox/001.msg"

  if out=$(run_control "$dir" t1 resume); then fail 'invalid effort was allowed'; fi
  assert_contains "$out" 'invalid saved effort' 'invalid effort must explain how to resume'
  [ ! -e "$state/t1.control-relaunch" ] || fail 'invalid effort reached the launch transaction'

  # An incomplete older checkpoint cannot inherit the replacement harness.
  sed '/^harness=/d; s/^effort=.*/effort=high/' "$state/t1.parked" > "$state/t1.parked.tmp"
  mv "$state/t1.parked.tmp" "$state/t1.parked"
  printf 'harness=claude\nspawn_gen=replacement\n' >> "$state/t1.meta"
  if out=$(run_control "$dir" t1 resume); then fail 'profile mixed axes from two launches'; fi
  assert_contains "$out" 'incomplete saved profile from an earlier launch' 'the incomplete launch must explain how to resume'
  [ ! -e "$state/t1.control-relaunch" ] || fail 'incomplete checkpoint reached the launch transaction'
  [ -f "$state/t1.parked" ] && [ -s "$state/t1.inbox/001.msg" ] || fail 'refusal discarded the parking record or response'
  pass 'resume refuses a damaged saved profile before launch and keeps the pending response'
}

test_resume_identity_comes_from_saved_launch() {
  local dir
  dir=$(new_case resume-identity)
  python3 - "$ROOT" "$dir" <<'PYIDENTITY'
import json, subprocess, sys
from pathlib import Path
root, base = map(Path, sys.argv[1:])
state=base/'home/state'; sessions=base/'sessions.jsonl'; transcript=base/'chat.jsonl'
identifier='11111111-2222-4333-8444-555555555555'
for harness, header in [('codex', {'type':'session_meta','payload':{'id':identifier}}),
                        ('claude', {'sessionId':identifier})]:
    transcript.write_text(json.dumps(header)+'\n')
    sessions.write_text(json.dumps({'launch':'old','harness':harness,'status':'archived','session':str(transcript)})+'\n'+json.dumps({'launch':'new','harness':harness,'status':'active','session':'/missing'})+'\n')
    (state/'t1.parked').write_text(f'spawn_gen=old\nharness={harness}\nsessions_file={sessions}\n')
    cmd=[sys.executable,str(root/'bin/fm_task_sessions.py'),'resume-id',str(state),'t1']
    assert subprocess.check_output(cmd,text=True).strip()==identifier
    transcript.unlink()
    result=subprocess.run(cmd,text=True,capture_output=True)
    assert result.returncode and not result.stdout and 'no readable' in result.stderr
transcript.write_text(json.dumps({'sessionId':identifier})+'\n')
sessions.write_text(json.dumps({'harness':'claude','session':str(transcript),'status':'unknown'})+'\n')
(state/'t1.parked').write_text(f'harness=claude\nsessions_file={sessions}\n')
result=subprocess.run(cmd,text=True,capture_output=True)
assert result.returncode and not result.stdout and 'generation' in result.stderr
print('ok - native resume selects the saved launch, including after a failed replacement; missing transcript explains fallback')
PYIDENTITY
}

test_relaunch_only_flags_are_rejected_on_other_verbs() {
  local dir out rc
  dir=$(new_case flags)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  out=$(run_control "$dir" t1 exit --harness codex); rc=$?
  expect_code 1 "$rc" "--harness should not apply to exit"
  assert_contains "$out" "apply to 'relaunch' or 'resume'" "the refusal should scope the flags"
  pass "fm-control: profile flags belong to relaunch/resume and refuse on exit"
}

# --- 5. lifecycle states ----------------------------------------------------

test_worker_resource_cleanup() {
  local dir out rc
  dir=$(new_case resources)
  add_task "$dir" t1 claude
  printf 'spawn_gen=test\nprocess_scope=%s/state/t1:test\n' "$dir/home" >> "$dir/home/state/t1.meta"
  # The helper uses only disposable real children, including a detached child
  # that clears its environment on Linux (the browser MCP failure mode).
  python3 - "$ROOT" "$dir" <<'PY' || fail 'worker cleanup fixture failed'
import os, pathlib, shlex, subprocess, sys, time
root, directory = map(pathlib.Path, sys.argv[1:])
tool = root / 'bin/fm-worker-processes.py'
scope = f'{directory}/home/state/t1:test'
fixture = directory / 'children.py'
fixture.write_text('''import os,subprocess,sys,time
from pathlib import Path
env={} if sys.platform=='linux' else os.environ.copy()
child=subprocess.Popen(['sleep','60'],env=env,start_new_session=True)
Path(sys.argv[1]).write_text(str(child.pid))
if len(sys.argv)>2: time.sleep(60)
''')
def launch(scope, path, hold=False):
    command = shlex.join([sys.executable, str(fixture), str(path)] + (['hold'] if hold else []))
    return subprocess.Popen([sys.executable,str(tool),'run',scope,command],
                            env=dict(os.environ,FM_WORKER_PROCESS_SCOPE=scope))
def ready(path):
    for _ in range(100):
        if path.exists(): return
        time.sleep(.1)
    raise AssertionError('fixture did not launch')
natural = launch(scope, directory/'natural.pid')
assert natural.wait(timeout=15)==0
pid=int((directory/'natural.pid').read_text())
try: os.kill(pid,0)
except ProcessLookupError: pass
else: raise AssertionError('automatic close leaked its detached child')
worker=launch(scope,directory/'worker.pid',True)
other=launch(scope+'-other-home',directory/'other.pid',True)
for path in ['worker.pid','other.pid']: ready(directory/path)
(directory/'wrappers').write_text(f'{worker.pid} {other.pid}')
PY
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "already-stopped exit must reclaim resources: $out"
  python3 - "$ROOT" "$dir" <<'PY' || fail 'worker resource ownership regression'
import os,pathlib,subprocess,sys
root,directory=map(pathlib.Path,sys.argv[1:])
def alive(pid):
    result=subprocess.run(['ps','-o','stat=','-p',str(pid)],capture_output=True,text=True)
    return bool(result.stdout.strip()) and not result.stdout.strip().startswith('Z')
worker,other=map(int,(directory/'wrappers').read_text().split())
try:
    assert not alive(worker), 'exit leaked wrapper'
    assert not alive(int((directory/'worker.pid').read_text())), 'exit leaked child'
    assert alive(other), 'exit touched another scope'
    assert alive(int((directory/'other.pid').read_text())), 'exit touched another child'
finally:
    os.kill(other,15)
PY
  pass "worker return and already-stopped exit reclaim detached resources without touching another scope"
}

test_worker_wrapper_reaps_orphans_while_running() {
  local dir
  dir=$(new_case reap)
  python3 - "$ROOT" "$dir" <<'PY' || fail 'a running worker wrapper left exited orphans as zombies'
import os, pathlib, shlex, subprocess, sys, time
root, directory = map(pathlib.Path, sys.argv[1:])
scope = f'{directory}/home/state/t1:reap'
# The worker double-forks short-lived orphans and keeps running.
command = 'for i in 1 2 3 4 5; do (sleep 0.1 &) ; done; sleep 3'
wrapper = subprocess.Popen([sys.executable, str(root/'bin/fm-worker-processes.py'), 'run', scope, command],
                           env=dict(os.environ, FM_WORKER_PROCESS_SCOPE=scope))
time.sleep(1.5)
out = subprocess.run(['ps', '-o', 'stat=', '--ppid', str(wrapper.pid)], capture_output=True, text=True).stdout
zombies = [s for s in out.split() if s.startswith('Z')]
assert wrapper.wait(timeout=15) == 0, 'wrapper must return the worker exit code'
if sys.platform == 'linux':
    assert not zombies, f'{len(zombies)} zombie(s) under a running wrapper'
PY
  pass "a running worker wrapper reaps exited orphans immediately and keeps the worker exit code"
}

test_worker_cleanup_keeps_process_event_runners() {
  local dir
  dir=$(new_case runner)
  python3 - "$ROOT" "$dir" <<'PY' || fail 'a board listener armed by a worker must outlive that worker'
import os, pathlib, shlex, signal, subprocess, sys
root, directory = map(pathlib.Path, sys.argv[1:])
scope = f'{directory}/home/state/t1:runner'
# The worker detaches one process-event runner the way bin/fm-procevent.sh
# isolate_process does (own group, FM_PROCEVENT_RUNNER_GROUP=<its pid>, worker
# scope removed) with a long-lived child, plus one ordinary temporary child.
record = shlex.quote(str(directory / 'runner.pid'))
runner = ("perl -e 'defined(my $p=fork) or exit 1; if(!$p){setpgrp(0,0); "
          "$ENV{FM_PROCEVENT_RUNNER_GROUP}=$$; delete $ENV{FM_WORKER_PROCESS_SCOPE}; "
          "exec(\"sh\",\"-c\",\"sleep 60 & echo \\$\\$ \\$! > \" . $ARGV[0] . \"; wait\")} exit 0' " + record)
command = runner + '; (sleep 60 & echo $! > ' + shlex.quote(str(directory / 'temp.pid')) + '); sleep 1'
wrapper = subprocess.Popen([sys.executable, str(root / 'bin/fm-worker-processes.py'), 'run', scope, command],
                           env=dict(os.environ, FM_WORKER_PROCESS_SCOPE=scope))
assert wrapper.wait(timeout=30) == 0
def alive(pid):
    out = subprocess.run(['ps', '-o', 'stat=', '-p', str(pid)], capture_output=True, text=True).stdout.strip()
    return bool(out) and not out.startswith('Z')
leader, child = map(int, (directory / 'runner.pid').read_text().split())
temp = int((directory / 'temp.pid').read_text())
try:
    assert not alive(temp), 'worker cleanup leaked its ordinary temporary child'
    assert alive(leader), 'worker cleanup killed the process-event runner'
    assert alive(child), 'worker cleanup killed the runner child'
finally:
    for pid in (child, leader):
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
PY
  pass "worker cleanup keeps a process-event runner and its children while reclaiming ordinary temporary processes"
}

test_worker_wrapper_owns_one_private_session_bus() {
  local dir
  if [ "$(uname -s)" != Linux ] || ! command -v dbus-daemon >/dev/null 2>&1; then
    printf 'skip: worker session bus: Linux dbus-daemon absent\n'
    return 0
  fi
  dir=$(new_case bus)
  python3 - "$ROOT" "$dir" <<'PY' || fail 'a worker without a session bus must get one private bus that dies with it'
import os, pathlib, subprocess, sys
root, directory = map(pathlib.Path, sys.argv[1:])
scope = f'{directory}/home/state/t1:bus'
env = {k: v for k, v in os.environ.items() if k != 'DBUS_SESSION_BUS_ADDRESS'}
env['FM_WORKER_PROCESS_SCOPE'] = scope
out = subprocess.run([sys.executable, str(root/'bin/fm-worker-processes.py'), 'run', scope,
                      'echo "$DBUS_SESSION_BUS_ADDRESS"; echo "$DBUS_SESSION_BUS_ADDRESS"'],
                     env=env, capture_output=True, text=True, timeout=30)
assert out.returncode == 0, out.stderr
first, second = out.stdout.split()
assert first == second and first.startswith('unix:path='), out.stdout
socket = first.split('=', 1)[1].split(',')[0]
assert socket not in pathlib.Path('/proc/net/unix').read_text(), 'private bus outlived its worker'
PY
  pass "a worker launched without a session bus gets one private bus that closes with the worker"
}

test_already_stopped_exit_is_idempotent() {
  local dir out rc
  dir=$(new_case idempotent)
  add_task "$dir" t1 claude
  alive_as "$dir" zsh
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exiting an already-stopped agent should succeed"
  assert_contains "$out" "already-stopped t1" "the outcome should say it was already stopped"
  [ -z "$(literals "$dir")" ] || fail "an already-stopped agent must not be sent an exit command"
  pass "fm-control exit: an already-stopped agent is idempotent success with no bytes sent"
}

test_missing_tmux_endpoint_refuses_rather_than_claiming_a_stop() {
  local dir out rc
  dir=$(new_case gone)
  add_task "$dir" t1 claude
  : > "$dir/fake/windows"
  out=$(run_control "$dir" t1 exit); rc=$?
  # `missing` on tmux is not a finding about the endpoint. A task record carries
  # no socket identity for it, and any inventory describes only the tmux server
  # this process addresses, so a window that is merely on a server this seat
  # cannot reach is indistinguishable from one that was destroyed. exit refuses
  # rather than claim a stop it cannot see, and sends nothing to an address it
  # cannot trust. Reclaim of a destroyed endpoint is Herdr-only
  # (docs/agent-control.md "Reclaiming a task whose endpoint is gone").
  expect_code 1 "$rc" "a tmux endpoint whose absence cannot be proven must refuse"
  assert_not_contains "$out" "endpoint-gone" "exit must not report a stop it could not prove"
  [ -z "$(literals "$dir")" ] || fail "nothing may be sent into an endpoint exit cannot trust"
  pass "fm-control exit: an unprovable tmux endpoint refuses instead of claiming the agent stopped"
}

test_interrupt_refuses_when_no_agent_runs() {
  local dir out rc
  dir=$(new_case nointerrupt)
  add_task "$dir" t1 claude
  alive_as "$dir" zsh
  out=$(run_control "$dir" t1 interrupt); rc=$?
  expect_code 1 "$rc" "interrupting a stopped agent should refuse"
  assert_contains "$out" "nothing to interrupt" "the refusal should say there is no agent"
  [ -z "$(keys_sent "$dir")" ] || fail "no key should reach a stopped agent"
  pass "fm-control interrupt: refuses when no agent is running rather than keying a shell"
}

test_ambiguous_endpoint_refuses() {
  local dir out rc
  dir=$(new_case ambiguous)
  add_task "$dir" t1 claude
  alive_as "$dir" some-unrelated-process
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "an unattributed endpoint should refuse"
  assert_contains "$out" "positively classified" "the refusal should name the missing attribution"
  [ -z "$(literals "$dir")" ] || fail "an unattributed endpoint must receive no bytes"
  pass "fm-control exit: an endpoint whose process cannot be attributed refuses"
}

test_busy_agent_is_interrupted_before_the_exit_command() {
  local dir out rc
  dir=$(new_case busy)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  # Arm the semantic busy contract and record a busy turn, exactly as the
  # harness's own lifecycle hook would.
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exiting a busy agent should succeed"$'\n'"$out"
  [ "$(keys_sent "$dir")" = "Escape" ] \
    || fail "a busy agent should be interrupted once before its exit command, got: $(keys_sent "$dir")"
  [ "$(literals "$dir")" = "/exit" ] || fail "the exit command should follow the interrupt"
  pass "fm-control exit: a busy agent receives interrupt delivery before the exit command"
}

exit_picker_screen() {
  printf '%s\n' \
    'Background work is running' \
    '❯ 1. Exit and stop tasks' \
    'The following will stop when you exit:' \
    'shell · sleep 300' \
    '  2. Move to background and exit' \
    '  3. Stay' \
    'Enter to confirm · Esc to cancel'
}

test_exit_defers_an_open_background_picker() {
  local dir out rc
  dir=$(new_case open-picker)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  exit_picker_screen | sed 's/Enter to confirm · Esc to cancel/enter to confirm · esc to cancel/' > "$dir/fake/pane"
  : > "$dir/fake/escape-closes"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 75 "$rc" "an open exit picker should defer"$'\n'"$out"
  assert_contains "$out" "exit-deferred t1: background work is still running" \
    "the deferral should name the running background work"
  [ ! -s "$dir/fake/literal" ] || fail "an open picker must not be typed into"
  [ "$(cat "$dir/fake/keys")" = Escape ] || fail "only the picker's cancel key should be sent, got: $(cat "$dir/fake/keys")"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "the agent must keep running"
  pass "fm-control exit: an already-open background-task picker is cancelled and the exit deferred"
}

test_exit_refuses_a_picker_that_stays_open() {
  local dir out rc
  dir=$(new_case stuck-picker)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  exit_picker_screen > "$dir/fake/pane"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "a picker that ignores its cancel key should refuse"$'\n'"$out"
  assert_contains "$out" "stayed open after its cancel key" "the refusal should name the open picker"
  grep -qx Enter "$dir/fake/keys" && fail "a picker must never receive Enter"
  pass "fm-control exit: a picker that stays open after Esc refuses without Enter"
}

test_exit_leaves_the_background_task_details() {
  local dir gen out rc
  dir=$(new_case task-details)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 --state idle --source fm-spawn --event seed)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  cat > "$dir/fake/pane" <<'SCREEN'
  Background shell
  Status:   running
  Runtime:  5s
  Command:  sleep 300
  Output
  ← to go back · x to stop · enter/space to close · esc to close
SCREEN
  printf '  ⏵⏵ bypass permissions on · 1 shell · enter to view tasks\n' > "$dir/fake/task-focus"
  exit_picker_screen > "$dir/fake/after-enter"
  : > "$dir/fake/escape-closes"
  out=$(env FM_FAKE_NEVER_DIES=1 PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" \
    FM_FAKE_DIR="$dir/fake" FM_CONTROL_POLL=0.01 "$CONTROL" t1 exit 2>&1); rc=$?
  expect_code 75 "$rc" "the worker must defer cleanly after leaving the task viewer"$'\n'"$out"
  [ "$(cat "$dir/fake/keys")" = $'Escape\nUp\nEnter\nEscape' ] ||
    fail "the exit must navigate to the composer and cancel the exit picker: $(cat "$dir/fake/keys")"
  [ "$(literals "$dir")" = /exit ] || fail "the exit command must be sent once"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "background work must keep running"
  pass "fm-control exit: the Claude task details return to the composer, then the exit picker defers"
}

test_exit_defers_instead_of_the_confirming_enter() {
  local dir out rc enters
  dir=$(new_case confirm-picker)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  exit_picker_screen > "$dir/fake/after-enter"
  : > "$dir/fake/escape-closes"
  out=$(env FM_FAKE_NEVER_DIES=1 PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" \
    FM_FAKE_DIR="$dir/fake" FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 \
    "$CONTROL" t1 exit 2>&1); rc=$?
  expect_code 75 "$rc" "the picker opened by the exit command should defer"$'\n'"$out"
  assert_contains "$out" "exit-deferred t1" "the deferral should be named"
  [ "$(literals "$dir")" = /exit ] || fail "the exit command should still be typed, got '$(literals "$dir")'"
  enters=$(grep -c '^Enter$' "$dir/fake/keys" || true)
  [ "$enters" -eq 1 ] || fail "only the submitting Enter should be sent, got $enters"
  [ "$(keys_sent "$dir")" = Escape ] || fail "the picker should be cancelled with Escape, got: $(keys_sent "$dir")"
  pass "fm-control exit: the picker opened by the exit command is cancelled, never confirmed"
}

# The submit reads a cleared composer before the picker renders, so it reports
# delivery and no read inside it sees the picker. Recognize it during the stop
# wait, even when each process-state read is slow.
test_exit_names_a_picker_that_renders_after_the_submit() {
  local dir out rc
  dir=$(new_case late-picker)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  exit_picker_screen > "$dir/fake/after-enter"
  : > "$dir/fake/escape-closes"
  printf '1' > "$dir/fake/after-enter-late"
  printf '0.3' > "$dir/fake/after-enter-state-delay"
  rm -f -- "$dir/fakebin/sleep"
  out=$(env FM_FAKE_NEVER_DIES=1 PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" \
    FM_FAKE_DIR="$dir/fake" FM_CONTROL_POLL=0.5 FM_CONTROL_EXIT_WAIT=5 \
    "$CONTROL" t1 exit 2>&1); rc=$?
  expect_code 75 "$rc" "a picker that renders after the submit should defer"$'\n'"$out"
  [ "$(cat "$dir/fake/after-enter-late")" = 0 ] \
    || fail "the submit should have read the ordinary pane once after Enter"
  assert_contains "$out" "exit-deferred t1" "the deferral should be named"
  assert_not_contains "$out" "did not stop within" \
    "a recognised picker must not fall back to the generic timeout message"
  [ "$(cat "$dir/fake/keys")" = $'Enter\nEscape' ] \
    || fail "only the submitting Enter and the picker's Escape should be sent"
  [ -s "$dir/fake/after-enter-state-reads" ] || fail "no slow state read was exercised"
  awk '$2 == "Enter" { submit = $1 } $2 == "Escape" { cancel = $1 }
    END { elapsed = cancel - submit; printf "# picker cancelled after %.3f s\n", elapsed
          exit !(submit && cancel && elapsed > 0 && elapsed < 4) }' "$dir/fake/key-times" \
    || fail "the picker should be cancelled before the 5 s stop wait expires"
  pass "fm-control exit: a picker that renders after submit is cancelled during the stop wait"
}

test_exit_budget_counts_slow_state_reads() {
  local dir out rc
  dir=$(new_case slow-stop)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  printf '0.4' > "$dir/fake/after-enter-state-delay"
  rm -f -- "$dir/fakebin/sleep"
  out=$(env FM_FAKE_NEVER_DIES=1 PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" \
    FM_FAKE_DIR="$dir/fake" FM_CONTROL_POLL=0.1 FM_CONTROL_EXIT_WAIT=0.25 \
    "$CONTROL" t1 exit 2>&1); rc=$?
  expect_code 1 "$rc" "an agent that stays alive should time out"$'\n'"$out"
  assert_contains "$out" "the agent did not stop within 0.25s" "a timeout should name its budget"
  [ "$(cat "$dir/fake/after-enter-state-reads")" = read ] \
    || fail "the first slow state read exhausted the budget, but more reads were started"

  : > "$dir/fake/keys"
  : > "$dir/fake/after-enter-state-reads"
  : > "$dir/fake/stop-on-state-read"
  out=$(env FM_FAKE_NEVER_DIES=1 PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" \
    FM_FAKE_DIR="$dir/fake" FM_CONTROL_POLL=0.1 FM_CONTROL_EXIT_WAIT=0.25 \
    "$CONTROL" t1 exit 2>&1); rc=$?
  expect_code 0 "$rc" "a slow read that proves the agent exited should still succeed"$'\n'"$out"
  [ -s "$dir/fake/after-enter-state-reads" ] || fail "no slow state read verified the exit"
  pass "fm-control exit: slow state reads consume the budget and can still prove a stop"
}

test_idle_agent_is_not_interrupted() {
  local dir out rc gen
  dir=$(new_case idle)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 --state idle --source fm-spawn --event seed)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exiting an idle agent should succeed"$'\n'"$out"
  [ -z "$(keys_sent "$dir")" ] \
    || fail "an idle agent needs no interrupt, got keys: $(keys_sent "$dir")"
  [ "$(literals "$dir")" = "/exit" ] || fail "the exit command should still be sent"
  pass "fm-control exit: an idle agent goes straight to its exit command"
}

test_exit_drops_meta_busy_gen_with_the_sidecar() {
  local dir out rc gen changed
  dir=$(new_case codex-retire)
  add_task "$dir" t1 codex
  alive_as "$dir" codex
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  grep -v '^busy_gen=' "$dir/home/state/t1.meta" > "$dir/expected.meta"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exiting a codex agent should succeed"$'\n'"$out"
  [ ! -e "$dir/home/state/t1.busy-gen" ] && [ ! -e "$dir/home/state/t1.busy-state" ] \
    || fail "exit should retire the busy sidecar and record"
  changed=$(diff "$dir/expected.meta" "$dir/home/state/t1.meta") \
    || fail "exit should drop only busy_gen from the task record:"$'\n'"$changed"
  pass "fm-control exit: retiring a codex incarnation drops busy_gen with the sidecar"
}

test_interrupt_without_acknowledgement_preserves_busy_state() {
  local dir gen before after out rc
  dir=$(new_case unconfirmed)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  before=$(cat "$dir/home/state/t1.busy-state")
  out=$(run_control "$dir" t1 interrupt); rc=$?
  expect_code 0 "$rc" "an interrupt without acknowledgement should still deliver"$'\n'"$out"
  after=$(cat "$dir/home/state/t1.busy-state")
  grep -q "^busy_gen=$gen$" "$dir/home/state/t1.meta" \
    || fail "an interrupt must leave the task record's busy_gen in place"
  [ "$after" = "$before" ] || fail "an unconfirmed interrupt must preserve adapter-owned busy state"
  assert_contains "$out" "verified=agent-alive cancel=unconfirmed" \
    "the result should distinguish delivery proof from unconfirmed cancellation"
  assert_not_contains "$out" "cancel=confirmed" \
    "an adapter without acknowledgement must not report cancellation"
  pass "fm-control interrupt: unconfirmed delivery preserves observed busy state"
}

test_exit_accepts_agent_stopped_by_busy_interrupt() {
  local dir out rc gen
  dir=$(new_case interrupt-stops)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  out=$(FM_FAKE_INTERRUPT_STOPS_AGENT=1 run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exit should accept a busy agent stopped by interrupt"$'\n'"$out"
  assert_contains "$out" "stopped t1 harness=claude" \
    "the authoritative gone-state should complete exit successfully"
  [ "$(keys_sent "$dir")" = Escape ] \
    || fail "exit should deliver the busy agent's interrupt sequence"
  [ -z "$(literals "$dir")" ] \
    || fail "exit should not type a command after interrupt already stopped the agent"
  [ ! -e "$dir/home/state/t1.busy-gen" ] && [ ! -e "$dir/home/state/t1.busy-state" ] \
    || fail "exit should retire busy wiring for an agent stopped by interrupt"
  pass "fm-control exit: an interrupt-stopped agent satisfies the gone-state postcondition"
}

# A Codex pane stopped on its startup update notice has no composer, so exit
# refuses; the refusal must carry what the screen shows, because that screen
# is the only place the reason is visible.
codex_update_screen() {
  printf '%s\n' \
    '  Update available! 0.169.0 -> 0.169.1' \
    '' \
    '> 1. Update now' \
    '  2. Skip' \
    '  3. Skip until next version' \
    '' \
    '  Press enter to continue · esc to skip'
}

test_failed_exit_shows_the_agent_screen() {
  local dir out rc
  dir=$(new_case update-notice)
  add_task "$dir" t1 codex
  alive_as "$dir" codex
  codex_update_screen > "$dir/fake/pane"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "exit should refuse a codex pane with no composer"$'\n'"$out"
  assert_contains "$out" "Update available! 0.169.0 -> 0.169.1" \
    "the refusal should show the dialog the agent is stopped on"
  assert_contains "$out" "Skip until next version" \
    "the refusal should show the dialog's options"
  [ ! -s "$dir/fake/literal" ] || fail "nothing should be typed into the dialog"
  [ "$(cat "$dir/fake/command")" = codex ] || fail "the agent must keep running"
  pass "fm-control exit: a refused exit shows the agent's visible screen"
}

test_agent_that_does_not_stop_fails_closed() {
  local dir out rc gen
  dir=$(new_case stubborn)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  out=$(env FM_FAKE_NEVER_DIES=1 PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" \
    FM_FAKE_DIR="$dir/fake" FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 \
    "$CONTROL" t1 exit 2>&1); rc=$?
  expect_code 1 "$rc" "an agent that ignores its exit command should fail closed"
  assert_contains "$out" "did not stop" "the failure should say the agent did not stop"
  assert_contains "$out" "exit-delivered t1 interrupt=delivered verified=agent-alive cancel=unconfirmed exit-command=delivered agent-state=alive exit=unconfirmed" \
    "the failure should distinguish delivered lifecycle input from the unconfirmed exit"
  assert_not_contains "$out" "nothing was changed" \
    "the failure must not deny the lifecycle input that was delivered"
  [ "$(keys_sent "$dir")" = Escape ] \
    || fail "a stubborn busy agent should receive its interrupt sequence"
  [ "$(literals "$dir")" = /exit ] \
    || fail "a stubborn busy agent should receive its exit command"
  grep -q "^busy_gen=$gen$" "$dir/home/state/t1.meta" \
    || fail "a failed exit must leave busy_gen in the task record"
  pass "fm-control exit: a stubborn agent reports delivered input and an unconfirmed exit"
}



# --- 6. marker non-regression -----------------------------------------------

test_secondmate_control_command_carries_no_marker() {
  local dir out rc typed home
  dir=$(new_case sm-marker)
  home="$dir/home"
  add_task "$dir" domain claude secondmate
  # A secondmate's worktree IS its home; give it the marker its records need.
  printf '%s\n' domain > "$dir/wt-domain/.fm-secondmate-home"
  alive_as "$dir" claude
  out=$(run_control "$dir" domain exit); rc=$?
  expect_code 0 "$rc" "exiting a secondmate's agent should succeed"$'\n'"$out"
  typed=$(literals "$dir")
  [ "$typed" = "/exit" ] \
    || fail "a secondmate control command must be the bare exit command, got: $typed"
  case "$typed" in
    *"$FM_FROMFIRST_MARK"*) fail "a control command must never carry the from-firstmate marker" ;;
  esac
  case "$typed" in
    *corr=*) fail "a control command must never carry a pending-reply correlation id" ;;
  esac
  [ -z "$(find "$home/state/pending-replies" -type f 2>/dev/null | head -n 1)" ] \
    || fail "a control command must not open a pending-reply expectation"
  pass "fm-control: a lifecycle command to a secondmate is unmarked and opens no reply expectation"
}

test_fm_send_still_marks_the_same_secondmate_task() {
  local dir log out rc
  dir=$(new_case sm-send)
  add_task "$dir" domain claude secondmate
  log="$dir/fake/sendlog"
  : > "$log"
  out=$(env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    FM_SEND_SETTLE=0 FM_ROOT_OVERRIDE="$dir/home" \
    "$SEND" domain "audit the build" 2>&1); rc=$?
  expect_code 0 "$rc" "fm-send to a secondmate should still succeed"$'\n'"$out"
  # The marked steer rides fm-send's durable inbox plane; only the doorbell is
  # typed, so the marker is asserted on the recorded body.
  case "$(bash -c '. "$1"; fm_task_inbox_body "$2"' _ "$ROOT/bin/fm-task-inbox-lib.sh" \
    "$dir/home/state/domain.inbox/001.msg")" in
    "$FM_FROMFIRST_MARK"*) : ;;
    *) fail "fm-send must still mark a kind=secondmate target: $(literals "$dir")" ;;
  esac
  pass "fm-control's arrival leaves fm-send's from-firstmate marking untouched"
}

# Only an adapter whose runtime records an exact per-pane agent session has a
# relaunch resume form, and only a reference its OWN agent reported may be
# handed to it: resuming another adapter's reference would inject that agent's
# conversation into this launch. Every other pair must print nothing so the
# relaunch stays a fresh session exactly as it does today.



test_relay_generation_and_lost_callback() {
  local dir gen
  dir=$(new_case relay-reconcile)
  add_task "$dir" t1 claude
  gen=$(bash "$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\nsessions_file=%s\n' "$gen" "$dir/home/data/t1/sessions.jsonl" >> "$dir/home/state/t1.meta"
  printf '{"status":"active","session":"fixture-session"}\n' > "$dir/home/data/t1/sessions.jsonl"
  printf requested > "$dir/home/data/t1/relay-request-$gen"
  printf 'safe point\n' > "$dir/home/data/t1/relay-note-$gen.md"
  # No checker or configuration exists: an accepted request must not recheck it.
  python3 "$ROOT/bin/fm-worker-relay.py" "$dir/home" "$dir/home/state" t1 "$gen" absent-checker
  [ -s "$dir/home/state/t1.relay-ready" ] || fail 'accepted request rechecked threshold'
  rm "$dir/home/state/t1.relay-ready"
  # Deliberately omit the second callback. Busy must defer; idle must recover.
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    python3 "$ROOT/bin/fm-worker-relay.py" --dispatch "$dir/home" "$dir/home/state"
  [ ! -e "$dir/home/data/t1/relay-control-$gen.log" ] || fail 'busy worker was relaunched'
  bash "$ROOT/bin/fm-busy-event.sh" apply "$dir/home/state" t1 unknown --gen "$gen" --source claude-hook --event stop >/dev/null
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    python3 "$ROOT/bin/fm-worker-relay.py" --dispatch "$dir/home" "$dir/home/state"
  grep -F 'incomplete; activity=unknown' "$dir/home/state/t1.relay-result" >/dev/null || fail 'unknown activity silently waited'
  rm "$dir/home/state/t1.relay-result"
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    python3 "$ROOT/bin/fm-worker-relay.py" --dispatch "$dir/home" "$dir/home/state"
  [ ! -e "$dir/home/state/t1.relay-result" ] || fail 'same unavailable verdict was reported twice'
  [ ! -e "$dir/home/data/t1/relay-control-$gen.log" ] || fail 'unknown activity was relaunched'
  bash "$ROOT/bin/fm-busy-event.sh" apply "$dir/home/state" t1 idle --gen "$gen" --source claude-hook --event stop >/dev/null
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    python3 "$ROOT/bin/fm-worker-relay.py" --dispatch "$dir/home" "$dir/home/state"
  # Missing profile fields deliberately make control fail: the owner must get
  # an actionable result instead of waiting for a callback that will not arrive.
  for _ in $(seq 1 200); do
    grep -qF "failed: worker context relay t1 incomplete" "$dir/home/state/t1.relay-result" 2>/dev/null && break
    sleep 0.1
  done
  grep -F 'failed: worker context relay t1 incomplete' "$dir/home/state/t1.relay-result" >/dev/null || fail 'lost callback was not reconciled to a result'
  mkdir -p "$dir/home/state/t1.inbox"
  printf 'schema=v1\n--\nFIRSTMATE_RELAY_GENERATION=old\nobsolete\n' > "$dir/home/state/t1.inbox/001.msg"
  printf 'schema=v1\n--\nkeep unrelated steering\n' > "$dir/home/state/t1.inbox/002.msg"
  printf 'schema=v1\n--\nFIRSTMATE_RELAY_GENERATION=%s\ncurrent\n' "$gen" > "$dir/home/state/t1.inbox/003.msg"
  printf 'schema=v1\n--\nContext relay threshold reached. Finish the current operation safely, then write /task/relay-note-old.md with objective\n' > "$dir/home/state/t1.inbox/004.msg"
  python3 "$ROOT/bin/fm-worker-relay.py" --retire "$dir/home/state" t1 "$gen"
  [ -s "$dir/home/state/t1.inbox/handled/001.msg" ] && [ -s "$dir/home/state/t1.inbox/handled/004.msg" ] || fail 'obsolete request retained'
  [ -s "$dir/home/state/t1.inbox/002.msg" ] && [ -s "$dir/home/state/t1.inbox/003.msg" ] || fail 'live steering retired'
  pass 'relay: accepted threshold, callback recovery, busy deferral and generation retirement'
}

# A completed Claude background job need not cause another Stop callback.
# Reconcile the existing durable deferral without interrupting a busy turn.
test_relay_waits_for_background_work() {
  local dir gen deferred
  dir=$(new_case relay-background)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  exit_picker_screen > "$dir/fake/pane"
  : > "$dir/fake/escape-closes"
  gen=$(bash "$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 --state idle --source claude-hook --event stop)
  printf 'busy_gen=%s\nsessions_file=%s\n' "$gen" "$dir/home/data/t1/sessions.jsonl" >> "$dir/home/state/t1.meta"
  printf '{"status":"active","session":"fixture-session"}\n' > "$dir/home/data/t1/sessions.jsonl"
  printf requested > "$dir/home/data/t1/relay-request-$gen"
  printf 'safe point\n' > "$dir/home/data/t1/relay-note-$gen.md"
  printf '["%s","checker",0]\n' "$gen" > "$dir/home/state/t1.relay-ready"
  env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" FM_CONTROL_POLL=0.01 \
    FM_CONTROL_SETTLE_WAIT=0.05 FM_CONTROL_EXIT_WAIT=0.05 \
    python3 "$ROOT/bin/fm-worker-relay.py" "$dir/home" "$dir/home/state" t1 "$gen" checker --control 0
  grep -F 'waiting for background work to finish' "$dir/home/state/t1.relay-result" >/dev/null \
    || fail "background work was not reported as a quiet wait: $(cat "$dir/home/state/t1.relay-result" 2>/dev/null)"
  grep -Fx 'phase=deferred:stopping' "$dir/home/state/t1.control-relaunch" >/dev/null \
    || fail 'the cancelled stop must be recorded as a deferral'
  deferred="$dir/home/data/t1/relay-deferred-$gen"
  [ -e "$deferred" ] || fail 'deferral was not recorded'
  [ "$(cat "$dir/fake/command")" = claude ] || fail 'the agent and its background work were stopped'
  : > "$dir/fake/keys"
  env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    python3 "$ROOT/bin/fm-worker-relay.py" --dispatch "$dir/home" "$dir/home/state"
  [ ! -e "$dir/home/state/t1.relay-ready" ] || fail 'idle recovery skipped the deferral cooldown'
  [ ! -s "$dir/fake/keys" ] || fail 'idle recovery typed during the deferral cooldown'
  # Use the existing record format and age its timestamp, as on an upgraded home.
  touch -t 200001010000 "$deferred"
  bash "$ROOT/bin/fm-busy-event.sh" apply "$dir/home/state" t1 busy --gen "$gen" --source claude-hook --event prompt >/dev/null
  env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    python3 "$ROOT/bin/fm-worker-relay.py" --dispatch "$dir/home" "$dir/home/state"
  [ ! -e "$dir/home/state/t1.relay-ready" ] || fail 'a busy turn was queued for retirement'
  [ ! -s "$dir/fake/keys" ] || fail 'a busy turn was interrupted'
  bash "$ROOT/bin/fm-busy-event.sh" apply "$dir/home/state" t1 idle --gen "$gen" --source claude-hook --event stop >/dev/null
  env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    FM_CONTROL_POLL=0.01 FM_CONTROL_SETTLE_WAIT=0.05 FM_CONTROL_EXIT_WAIT=0.05 \
    python3 "$ROOT/bin/fm-worker-relay.py" --dispatch "$dir/home" "$dir/home/state"
  for _ in $(seq 1 200); do
    [ ! -s "$dir/fake/literal" ] || break
    sleep 0.1
  done
  [ "$(literals "$dir")" = /exit ] || fail 'the deferred relay never retried from idle without a Stop callback'
  pass 'relay: background work is preserved and the durable deferral is retried only from idle'
}

# On 10 Dec relaunches that met another relaunch's Herdr presentation lock
# reported failure and woke supervision, though the worker kept running and the
# next pass would succeed. A `deferred:` contention is a quiet retry.
test_relay_defers_a_contended_relaunch() {
  local dir gen codebin result
  dir=$(new_case relay-contended)
  add_task "$dir" t1 claude
  codebin="$dir/code/bin"
  mkdir -p "$dir/code"
  cp -R "$ROOT/bin" "$codebin"
  printf '#!/usr/bin/env bash\necho "deferred: Herdr relaunch could not acquire its presentation lock for t1 before stopping the agent; another relaunch holds it and the agent keeps running" >&2\nexit 75\n' \
    > "$codebin/fm-control.sh"
  chmod +x "$codebin/fm-control.sh"
  gen=$(bash "$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 --state idle --source claude-hook --event stop)
  printf 'busy_gen=%s\nsessions_file=%s\nmodel=gpt-test\neffort=medium\n' "$gen" "$dir/home/data/t1/sessions.jsonl" >> "$dir/home/state/t1.meta"
  printf '{"status":"active","session":"fixture-session"}\n' > "$dir/home/data/t1/sessions.jsonl"
  printf requested > "$dir/home/data/t1/relay-request-$gen"
  printf 'safe point\n' > "$dir/home/data/t1/relay-note-$gen.md"
  printf '["%s","checker",0]\n' "$gen" > "$dir/home/state/t1.relay-ready"
  FM_HOME="$dir/home" FM_DIAGNOSTICS=0 \
    python3 "$codebin/fm-worker-relay.py" "$dir/home" "$dir/home/state" t1 "$gen" checker --control 0
  result=$(cat "$dir/home/state/t1.relay-result" 2>/dev/null)
  case "$result" in
    'working: context relay relaunch deferred while another relaunch finishes; diagnostic='*) ;;
    *) fail "a contended relaunch was not reported as a quiet wait: $result" ;;
  esac
  [ -e "$dir/home/data/t1/relay-deferred-$gen" ] || fail 'the contended relaunch was not kept for retry'
  pass 'relay: a relaunch deferred by another relaunch waits quietly for its retry'
}

test_task_job_survives_worker_scope() {
  local dir
  dir=$(new_case task-job)
  python3 - "$ROOT" "$dir" <<'PY' || fail 'task job did not survive worker exit'
import json, os, pathlib, shlex, subprocess, sys, time
root, directory = map(pathlib.Path, sys.argv[1:])
state=directory/'home/state'
scope=str(state/'t1')+':old'
(state/'t1.meta').write_text('kind=host\nprocess_scope='+scope+'\n')
job=directory/'job.py'
job.write_text('import time\nfrom pathlib import Path\np=Path('+repr(str(directory))+')\nwhile not (p/"finish").exists():\n (p/"tick").write_text(str(time.time()))\n time.sleep(.1)\n(p/"completed").write_text("once")\n')
command=shlex.join([sys.executable,str(root/'bin/fm-task-job.py'),str(state),'t1','long',sys.executable,str(job)])+'; sleep 1000'
worker=subprocess.Popen([sys.executable,str(root/'bin/fm-worker-processes.py'),'run',scope,command],env=dict(os.environ,FM_WORKER_PROCESS_SCOPE=scope))
def wait_for(test):
    for _ in range(200):
        if test(): return
        time.sleep(.1)
    raise AssertionError('condition did not complete')
record=state/'t1.jobs/long.json'
try:
    wait_for(record.exists)
    env=dict(os.environ);env.pop('FM_WORKER_PROCESS_SCOPE',None)
    subprocess.run([sys.executable,str(root/'bin/fm-task-job.py'),'--dispatch',str(state)],env=env,check=True)
    wait_for((directory/'tick').exists)
    before=(directory/'tick').read_text()
    worker.terminate();worker.wait(timeout=20)
    wait_for(lambda:(directory/'tick').read_text()!=before)
    (directory/'finish').touch()
    wait_for(lambda:json.loads(record.read_text())['state']=='done')
    assert json.loads(record.read_text())['exit_code']==0
    assert (directory/'completed').read_text()=='once'
finally:
    (directory/'finish').touch()
    if worker.poll() is None: worker.terminate();worker.wait(timeout=20)
PY
  pass 'explicit task job advances after conversation exit and completes once'
}

test_general_pause_stops_task_jobs() {
  local dir
  dir=$(new_case pause-task-jobs)
  add_task "$dir" t1 claude
  python3 - "$ROOT" "$dir" <<'PY' || fail 'general pause did not settle durable task jobs'
import json
import os
from pathlib import Path
import shlex
import signal
import subprocess
import sys
import time

root, directory = map(Path, sys.argv[1:])
home = directory / 'home'
state = home / 'state'
work = home / 'data/t1/work/other-copy'
work.mkdir(parents=True)
env = dict(os.environ, FM_HOME=str(home), FM_STATE_OVERRIDE=str(state),
           FM_DATA_OVERRIDE=str(home / 'data'), FM_FAKE_DIR=str(directory / 'fake'))
env.pop('FM_WORKER_PROCESS_SCOPE', None)
pause_env = dict(env, PATH=str(directory / 'fakebin') + ':' + env['PATH'])
tool = [sys.executable, str(root / 'bin/fm-task-job.py')]
pause = ['bash', str(root / 'bin/fm-pause-general.sh'), '--home-only']
declaration = 'paused: waiting for durable validation [wait-job=validation]'
(state / 't1.status').write_text(declaration + '\n')
child = work / 'descendant.pid'
suite_pid = work / 'suite.pid'
suite = work / 'pause-fixture.test.sh'
suite.write_text(f'printf "%s\\n" "$$" > {shlex.quote(str(suite_pid))}\n'
                 'while :; do sleep 1; done\n')
payload = ('import os, time; from pathlib import Path; '
           'Path("descendant.pid").write_text(str(os.getpid())); time.sleep(120)')
command = ('import subprocess, sys; '
           'subprocess.run([sys.executable, "-c", sys.argv[1]], start_new_session=True)')

def submit(name, *argv, task='t1'):
    result = subprocess.check_output(tool + [str(state), task, name, *argv], cwd=work, env=env)
    return Path(os.fsdecode(result.strip()))

def dispatch():
    subprocess.run(tool + ['--dispatch', str(state)], check=True, env=env)

def wait_for(test):
    for _ in range(600):
        if test():
            return
        time.sleep(0.05)
    raise AssertionError('condition did not complete')

def status(path):
    return json.loads(path.read_text())['state']

def gone(pid):
    result = subprocess.run(['ps', '-o', 'stat=', '-p', str(pid)], capture_output=True, text=True)
    return result.returncode != 0 or result.stdout.strip().startswith('Z')

running = submit('validation', sys.executable, '-c', command, payload)
testing = submit('tests', 'bash', str(root / 'bin/fm-test-run.sh'), '--jobs', '1', str(suite))
dispatch()
try:
    wait_for(lambda: all(path.exists() and path.stat().st_size > 0 for path in (child, suite_pid)))
    pending = submit('queued', 'touch', 'queued.started')
    subprocess.run(pause + ['on', '--also', 'exempt-parent'], check=True, env=pause_env)
    assert status(running) == 'stopped', f'job after pause: {status(running)}'
    assert json.loads(running.read_text())['stop_reason'] == 'general-pause'
    assert status(testing) == 'stopped', f'test job after pause: {status(testing)}'
    assert gone(int(child.read_text())), 'detached job descendant survived'
    assert gone(int(suite_pid.read_text())), 'suite running in the other copy survived'
    assert declaration in (home / 'data/t1/park-note.md').read_text()
    (state / 'covered.meta').write_text('kind=host\n')
    (state / 'delegated.meta').write_text('kind=host\n')
    delegations = home / 'data/.delegations'
    delegations.mkdir()
    (delegations / 'delegated').write_text('exempt-parent\n')
    covered = submit('new', 'true', task='covered')
    exempt = submit('allowed', 'true', task='delegated')
    dispatch()
    assert status(pending) == 'pending', f'queued job during pause: {status(pending)}'
    assert status(covered) == 'pending', 'general pause did not cover the unparked task'
    wait_for(lambda: status(exempt) == 'done')
    assert not (work / 'queued.started').exists()
    subprocess.run(pause + ['off'], check=True, env=pause_env)
    subprocess.run([sys.executable, str(root / 'bin/fm-pause-job.py'),
                    str(state), 't1', declaration], check=True, env=env)
    dispatch()
    assert status(pending) == 'pending', 'job ran before its owner resumed'
    # The resume controller retires this receipt after the worker is restored.
    (state / 't1.parked').unlink()
    retry = submit('validation-retry', 'touch', 'validation.retried')
    dispatch()
    wait_for(lambda: all(status(path) == 'done' for path in (retry, pending, covered)))
    assert (work / 'validation.retried').exists() and (work / 'queued.started').exists()
finally:
    for path in (child, suite_pid):
        if path.exists() and path.stat().st_size:
            pid = int(path.read_text())
            if not gone(pid):
                os.kill(pid, signal.SIGTERM)
    wait_for(lambda: all(status(path) in ('done', 'failed', 'stopped') for path in (running, testing)))
PY
  pass 'general pause stops a durable job and its detached descendant and holds pending work'
}

test_manual_park_stops_legacy_job() {
  local mode=${1:-declared} dir
  dir=$(new_case "park-legacy-job-$mode")
  add_task "$dir" t1 claude
  python3 - "$ROOT" "$dir" "$mode" <<'PY' || fail 'parking did not stop the pre-upgrade job'
import json
import os
from pathlib import Path
import subprocess
import sys
import time

root, directory = map(Path, sys.argv[1:3])
home = directory / 'home'
state = home / 'state'
jobs = state / 't1.jobs'
jobs.mkdir()
record = jobs / 'old.json'
declaration = 'paused [key=job]: [wait-job=old] work is running'
status = state / 't1.status'
status.write_text(declaration + '\n')
wait = declaration
if sys.argv[3] == 'resolved':
    with status.open('a') as stream:
        stream.write('resolved [key=job]: Relay received\n')
    wait = 'paused: [wait-own-jobs=old] Waiting for durable task jobs.'
with (state / 't1.meta').open('a') as meta:
    meta.write(f'spawn_gen=test\nprocess_scope={state.resolve()}/t1:test\n')
legacy = directory / 'fm-task-job.py'
# Model the old wrapper's argv, session, child PID and unmarked environment.
legacy.write_text("""
import json, subprocess, sys
from pathlib import Path
path = Path(sys.argv[2])
child = subprocess.Popen(['sleep', '300'], start_new_session=True)
path.write_text(json.dumps(dict(state='running', pid=child.pid)))
child.wait()
""")
wrapper = subprocess.Popen([sys.executable, str(legacy), '--run', str(record)],
                           start_new_session=True)
env = dict(os.environ, FM_HOME=str(home), FM_STATE_OVERRIDE=str(state),
           FM_DATA_OVERRIDE=str(home / 'data'), FM_FAKE_DIR=str(directory / 'fake'),
           PATH=str(directory / 'fakebin') + ':' + os.environ['PATH'])
pid = None
try:
    for _ in range(600):
        if record.exists() and record.stat().st_size > 0:
            break
        time.sleep(0.05)
    pid = json.loads(record.read_text())['pid']
    control = ['bash', str(root / 'bin/fm-control.sh'), 't1', 'park']
    subprocess.run(control + ['--when-idle'], check=True,
                   env=dict(env, FM_PARK_WAIT_JOB=wait))
    receipt = state / 't1.parked'
    assert 'park_keep_jobs=1' in receipt.read_text().splitlines(), 'job wait was lost from the parking receipt'
    assert wrapper.poll() is None and json.loads(record.read_text())['state'] == 'running', (
        'retiring the waiting conversation stopped its job')
    status.write_text(declaration + '\n')
    subprocess.run(control, check=True, env=env)
    assert 'park_keep_jobs=1' not in receipt.read_text().splitlines(), 'deliberate park left job dispatch admitted'
    assert json.loads(record.read_text())['stop_reason'] == 'park'
    assert json.loads(record.read_text())['state'] == 'stopped'
    wrapper.wait(timeout=10)
    probe = subprocess.run(['ps', '-o', 'stat=', '-p', str(pid)], capture_output=True, text=True)
    assert probe.returncode != 0 or probe.stdout.strip().startswith('Z')
finally:
    # The fixture controls these two processes even on a failed assertion.
    if wrapper.poll() is None:
        if pid is not None:
            try:
                os.kill(pid, 15)
            except ProcessLookupError:
                pass
        wrapper.terminate()
        wrapper.wait(timeout=10)
PY
  pass "a $mode job wait survives idle retirement and stops the job only on deliberate park"
}

test_pause_task_jobs() {
  test_general_pause_stops_task_jobs
  test_manual_park_stops_legacy_job
  test_manual_park_stops_legacy_job resolved
}

# A job is worker work the watcher starts, so it runs at the worker's priority;
# an automatic dispatch retry is the watcher's own and keeps its priority.
test_task_jobs_yield_like_their_worker() {
  local dir state base expected nice_of i
  dir=$(new_case task-job-priority)
  state="$dir/home/state"
  mkdir -p "$state/queued.jobs"
  printf 'kind=ship\n' > "$state/t2.meta"
  printf 'kind=ship\n' > "$state/queued.meta"
  nice_of='import os, sys; open(sys.argv[1] + ".tmp", "w").write(str(os.nice(0))); os.replace(sys.argv[1] + ".tmp", sys.argv[1])'
  base=$(python3 -c 'import os; print(os.nice(0))')
  expected=$((base + 10)); [ "$expected" -le 19 ] || expected=19
  (cd "$dir" && env -u FM_WORKER_PROCESS_SCOPE python3 "$ROOT/bin/fm-task-job.py" "$state" t2 suite \
    python3 -c "$nice_of" "$dir/job.nice" >/dev/null) || fail 'cannot submit the job'
  python3 -c 'import json, sys; json.dump(dict(kind="autodispatch", state="pending", cwd=sys.argv[3], env={},
    argv=["python3", "-c", sys.argv[1], sys.argv[2]]), open(sys.argv[4], "w"))' \
    "$nice_of" "$dir/retry.nice" "$dir" "$state/queued.jobs/autodispatch-a.json" || fail 'cannot queue the retry'
  env -u FM_WORKER_PROCESS_SCOPE -u FM_WORKER_NICE python3 "$ROOT/bin/fm-task-job.py" --dispatch "$state" ||
    fail 'dispatch failed'
  for ((i = 0; i < 300; i++)); do
    [ -s "$dir/job.nice" ] && [ -s "$dir/retry.nice" ] && break
    sleep 0.1
  done
  [ -s "$dir/job.nice" ] || fail 'the job did not run'
  [ -s "$dir/retry.nice" ] || fail 'the automatic dispatch retry did not run'
  [ "$(cat "$dir/job.nice")" = "$expected" ] ||
    fail "a worker job ran at priority $(cat "$dir/job.nice"), not the worker's $expected"
  [ "$(cat "$dir/retry.nice")" = "$base" ] ||
    fail "the automatic dispatch retry ran at priority $(cat "$dir/retry.nice"), not the watcher's $base"
  pass "a worker's job yields the CPU like its worker, and the watcher's own retry keeps its priority"
}

# Submission needs TASK.meta, so a jobs directory without it belongs to a torn-down
# task and only grows state; a stale "running" record must not keep it forever.
test_task_jobs_leave_with_their_task() {
  local dir state
  dir=$(new_case task-job-retire)
  state="$dir/home/state"
  mkdir -p "$state/live.jobs" "$state/gone.jobs" "$state/queued.jobs"
  printf 'kind=ship\n' > "$state/live.meta"
  printf '{"state":"done","argv":["true"]}' > "$state/live.jobs/a.json"
  printf '{"state":"running","pid":1,"argv":["true"]}' > "$state/gone.jobs/a.json"
  printf 'output\n' > "$state/gone.jobs/a.log"
  printf '{"kind":"autodispatch","state":"running","pid":1,"argv":["true"]}' > "$state/queued.jobs/autodispatch-a.json"
  env -u FM_WORKER_PROCESS_SCOPE python3 "$ROOT/bin/fm-task-job.py" --dispatch "$state" || fail 'dispatch failed'
  [ ! -e "$state/gone.jobs" ] || fail "a torn-down task's jobs directory stayed"
  [ -s "$state/live.jobs/a.json" ] || fail "a live task's job record was removed"
  [ -s "$state/queued.jobs/autodispatch-a.json" ] || fail "a queued task's live autodispatch retry was removed"
  pass "task job records leave with their task's metadata and stay while it lives or awaits its retry"
}

# Captain rule 27: a worker holding a live Lavish listener on a board it owns is
# not stopped, paused, relaunched or interrupted until the captain has been
# asked; FM_LAVISH_IN_USE_OK=1 is the one-line skip.
lavish_board_in_use() {  # <case-dir> <task-id> <live|free>
  local dir=$1 id=$2 board key listeners=''
  board="$dir/home/data/$id/report.html"
  printf '<h1>report</h1>\n' > "$board"
  mkdir -p "$dir/lavish"
  key=$(perl -MDigest::SHA=sha256_hex -MCwd=realpath -e 'print substr(sha256_hex(realpath(shift)),0,16)' "$board")
  printf '{"sessions":{"%s":{"key":"%s","file":"%s","status":"open","pending_prompts":0,"url":"http://127.0.0.1:14999/session/%s"}}}\n' \
    "$key" "$key" "$(cd "$(dirname "$board")" && pwd -P)/report.html" "$key" > "$dir/lavish/state.json"
  [ "$3" != live ] || listeners="{\"key\":\"$key\"}"
  printf '#!/usr/bin/env bash\nprintf %%s\\\\n '"'"'{"app":"lavish-axi","state_dir":"%s","listeners":[%s]}'"'"'\n' \
    "$dir/lavish" "$listeners" > "$dir/fakebin/curl"
  chmod +x "$dir/fakebin/curl"
}

test_live_lavish_board_blocks_stop_pause_and_relaunch() {
  local dir out rc verb
  dir=$(new_case lavish-in-use)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  lavish_board_in_use "$dir" t1 live
  for verb in interrupt exit park "relaunch --note n"; do
    # shellcheck disable=SC2086 # the verb may carry its own flags
    out=$(LAVISH_AXI_STATE_DIR="$dir/lavish" run_control "$dir" t1 $verb); rc=$?
    [ "$rc" -ne 0 ] || fail "$verb of a worker with a live Lavish board should be refused"
    assert_contains "$out" "refusing to ${verb%% *} task t1" "$verb should name the refusal"
    assert_contains "$out" "FM_LAVISH_IN_USE_OK=1" "$verb refusal should print the skip"
  done
  [ ! -s "$dir/fake/literal" ] && [ ! -s "$dir/fake/keys" ] \
    || fail "a refused lifecycle verb must send nothing to the agent"
  out=$(LAVISH_AXI_STATE_DIR="$dir/lavish" FM_LAVISH_IN_USE_OK=1 run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "the skip should let exit proceed"$'\n'"$out"
  assert_contains "$out" "stopped t1" "the skipped check should stop the agent"
  dir=$(new_case lavish-free)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  lavish_board_in_use "$dir" t1 free
  out=$(LAVISH_AXI_STATE_DIR="$dir/lavish" run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "a board with no live listener must not block exit"$'\n'"$out"
  pass "fm-control: a live Lavish board blocks interrupt, exit, park and relaunch until the skip"
}

test_relaunch_blocked_dispatch_keeps_owner_running() {
  local dir out rc
  dir=$(new_case relaunch-blocked-dispatch)
  mkdir -p "$dir/home/data/t1/work" "$dir/home/config"
  fm_test_tasks_toml "$dir/home/.tasks.toml"
  (cd "$dir/home" && tasks-axi add t1 'Pilot' --kind host --start && \
    tasks-axi add blocker 'Dependency' --kind host && tasks-axi block t1 --by blocker) >/dev/null
  printf '# pilot\n' > "$dir/home/data/t1/brief.md"
  {
    printf 'window=fmses:fm-t1\nendpoint_task_id=t1\n'
    printf 'worktree=%s\nproject=%s\n' "$dir/home/data/t1/work" "$dir/home/data/t1/work"
    printf 'harness=claude\nkind=host\nmodel=default\neffort=default\n'
  } > "$dir/home/state/t1.meta"
  printf 'fm-t1\n' > "$dir/fake/windows"
  printf '%s' "$dir/home/data/t1/work" > "$dir/fake/cwd"
  alive_as "$dir" claude
  out=$(run_control "$dir" t1 relaunch --note 'Continue pilot'); rc=$?
  expect_code 1 "$rc" "blocked dispatch must refuse relaunch"$'\n'"$out"
  assert_contains "$out" 'not dispatchable' 'the dispatch check must explain the refusal'
  [ -z "$(literals "$dir")" ] || fail 'blocked dispatch sent an exit command'
  [ "$(cat "$dir/fake/command")" = claude ] || fail 'blocked dispatch stopped the owner'
  pass 'relaunch refuses blocked dispatch before stopping its owner'
}

if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
  exit $?
fi

test_relay_generation_and_lost_callback
test_relay_waits_for_background_work
test_relay_defers_a_contended_relaunch
test_task_job_survives_worker_scope
test_pause_task_jobs
test_task_jobs_yield_like_their_worker
test_task_jobs_leave_with_their_task

test_live_lavish_board_blocks_stop_pause_and_relaunch
test_exit_types_each_harness_verified_command
test_codex_exit_samples_credits
test_interrupt_sends_each_harness_verified_key
test_unverified_harness_is_refused
test_harness_family_resolution
test_prefixed_recorded_harness_reaches_each_control_verb
test_backend_key_capability_matrix
test_harness_kind_capability
test_state_verified_backends_are_exactly_tmux_and_herdr
test_window_label_is_refused_with_the_exact_id
test_explicit_endpoint_is_refused
test_unknown_task_is_refused
test_record_bound_to_another_task_is_refused
test_remote_secondmate_is_refused_by_placement
test_interrupt_and_exit_lock_before_task_state_resolution
test_verb_allowlist_is_closed
test_busy_resume_defers_before_admission
test_ordinary_resume_respects_codex_floor
test_resume_requires_parking
test_relaunch_blocked_dispatch_keeps_owner_running
test_park_declared_waits_preserves_work
test_park_dependency_and_blocker_preserves_work
test_park_rejects_unrelated_resolution
test_automatic_park_keeps_a_deferred_relay_eligible
test_automatic_park_yields_to_a_new_turn
test_automatic_park_accepts_a_declared_task_job
test_reviewed_idle_park_skips_open_activities
test_incomplete_park_recovery_keeps_a_new_order
test_session_mechanics_preserve_declared_wait
test_park_refuses_active_or_undated_wait
test_manual_park_waits_on_backlog_blockers
test_park_under_general_pause_needs_no_date
test_pause_repairs_parked_record_with_live_process
test_automatic_park_checks_exempt_worker_wait
test_resume_identity_comes_from_saved_launch
test_resume_changed_policy_opens_choice
test_record_profile_for_next_resume
test_resume_refuses_damaged_saved_profiles
test_relaunch_only_flags_are_rejected_on_other_verbs
test_worker_resource_cleanup
test_worker_wrapper_reaps_orphans_while_running
test_worker_cleanup_keeps_process_event_runners
test_worker_wrapper_owns_one_private_session_bus
test_already_stopped_exit_is_idempotent
test_missing_tmux_endpoint_refuses_rather_than_claiming_a_stop
test_interrupt_refuses_when_no_agent_runs
test_ambiguous_endpoint_refuses
test_busy_agent_is_interrupted_before_the_exit_command
test_idle_agent_is_not_interrupted
test_exit_drops_meta_busy_gen_with_the_sidecar
test_exit_defers_an_open_background_picker
test_exit_refuses_a_picker_that_stays_open
test_exit_leaves_the_background_task_details
test_exit_defers_instead_of_the_confirming_enter
test_exit_names_a_picker_that_renders_after_the_submit
test_exit_budget_counts_slow_state_reads
test_interrupt_without_acknowledgement_preserves_busy_state
test_exit_accepts_agent_stopped_by_busy_interrupt
test_agent_that_does_not_stop_fails_closed
test_failed_exit_shows_the_agent_screen
test_secondmate_control_command_carries_no_marker
test_fm_send_still_marks_the_same_secondmate_task
