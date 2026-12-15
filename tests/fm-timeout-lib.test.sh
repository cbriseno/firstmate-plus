#!/usr/bin/env bash
# Behavior tests for bin/fm-timeout-lib.sh's bounds, fm_exec_timed and fm_run_timed:
# TERM to the command's process group at the bound, KILL once the grace has
# passed, a forwarded signal, the caller replaced rather than wrapped, and a
# refusal instead of an unbounded run when nothing on the host can enforce the
# bound. Most cases pin the perl watchdog, the preferred mechanism and the only
# one a stock macOS host has, under a PATH that holds no timeout variant; the
# GNU fallback case runs only where a real timeout exists.
# shellcheck disable=SC2016 # each bounded bash -c script expands its own arguments
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TEST_ORIGINAL_PATH=$PATH
TMP_ROOT=$(fm_test_tmproot fm-timeout-lib)

# A PATH with perl and the shell tools the bounded commands use, and no
# timeout variant: fm_exec_timed must take its perl watchdog here.
PERL_ONLY="$TMP_ROOT/perl-only-bin"
mkdir -p "$PERL_ONLY"
for tool in perl bash sleep; do
  ln -s "$(command -v "$tool")" "$PERL_ONLY/$tool"
done

# exec_timed <path> <seconds> <grace> <command...>: source the library under
# the ordinary PATH, then run the bounded call under <path> as the last command
# of a subshell, exactly as a real caller does.
exec_timed() {
  local path=$1
  shift
  (
    . "$ROOT/bin/fm-timeout-lib.sh"
    PATH=$path fm_exec_timed "$@"
  )
}

RUN124="$TMP_ROOT/run124-bin"
mkdir -p "$RUN124"
printf '#!/bin/sh\nshift 3\n"$@"\nexit 124\n' > "$RUN124/timeout"
chmod +x "$RUN124/timeout"

run_timed() {
  (
    . "$ROOT/bin/fm-timeout-lib.sh"
    PATH="$RUN124:$PATH" fm_run_timed "$@"
  )
}

wait_for_file() {  # <path>
  local i=0
  while [ ! -s "$1" ]; do
    i=$((i + 1))
    [ "$i" -lt 500 ] || fail "timed out waiting for $1"
    sleep 0.02
  done
}

test_passes_the_command_status_and_output_through() {
  local out rc=0
  out=$(exec_timed "$PERL_ONLY" 5 1 bash -c 'echo to-stdout; echo to-stderr >&2; exit 7' 2>&1) || rc=$?
  [ "$rc" -eq 7 ] || fail "the watchdog did not pass the command's own status through (rc=$rc)"
  assert_contains "$out" "to-stdout" "the watchdog lost the command's stdout"
  assert_contains "$out" "to-stderr" "the watchdog lost the command's stderr"
  pass "fm_exec_timed passes a command's status and output through unchanged"
}

# Exercise the installed system Bash explicitly, including stock macOS 3.2:
# neither a top-level call nor a subshell may abort before starting its command.
# Unset BASHPID so newer system Bash also covers the missing-variable case.
test_system_bash_preserves_completion_and_signal_statuses() {
  local mode status command out rc
  for mode in top-level subshell; do
    for status in 0 7 137 143; do
      case "$status" in
        137) command='echo ran; kill -KILL $$' ;;
        143) command='echo ran; kill -TERM $$' ;;
        *) command="echo ran; exit $status" ;;
      esac
      rc=0
      out=$(PATH=$PERL_ONLY /bin/bash -c '
        . "$1/bin/fm-timeout-lib.sh"
        unset BASHPID
        if [ "$2" = subshell ]; then
          ( fm_exec_timed 5 1 bash -c "$3" )
        else
          fm_exec_timed 5 1 bash -c "$3"
        fi
      ' _ "$ROOT" "$mode" "$command" 2>&1) || rc=$?
      [ "$rc" -eq "$status" ] || fail "system Bash $mode lost command status $status (rc=$rc: $out)"
      [ "$out" = ran ] || fail "system Bash $mode did not run the command cleanly: $out"
    done
  done
  pass "system Bash top-level and subshell calls preserve success, failure, and signal status"
}

# A command that honors TERM ends at the bound, long before the grace would
# have forced it, and is gone afterwards.
test_term_ends_a_cooperative_command_at_the_bound() {
  local dir rc=0 started elapsed pid
  dir="$TMP_ROOT/term"
  mkdir -p "$dir"
  started=$SECONDS
  exec_timed "$PERL_ONLY" 1 30 bash -c 'echo $$ > "$1"; exec sleep 300' _ "$dir/pid" || rc=$?
  elapsed=$((SECONDS - started))
  [ "$rc" -eq 124 ] || fail "an expired bound did not report 124 (rc=$rc)"
  [ "$elapsed" -ge 1 ] || fail "the bound fired before it elapsed (${elapsed}s)"
  [ "$elapsed" -lt 15 ] || fail "a TERM-honoring command waited out the grace (${elapsed}s): TERM was not sent at the bound"
  pid=$(cat "$dir/pid")
  ! kill -0 "$pid" 2>/dev/null || fail "the bounded command outlived its bound"
  pass "fm_exec_timed sends TERM at the bound and a cooperative command ends there"
}

# A command that ignores TERM survives the bound and is killed only once the
# grace has passed, so the grace is what separates the two.
test_kill_ends_a_term_ignoring_command_after_the_grace() {
  local dir rc=0 started elapsed pid
  dir="$TMP_ROOT/kill"
  mkdir -p "$dir"
  started=$SECONDS
  exec_timed "$PERL_ONLY" 1 2 bash -c 'trap "" TERM; echo $$ > "$1"; exec sleep 300' _ "$dir/pid" || rc=$?
  elapsed=$((SECONDS - started))
  [ "$rc" -eq 124 ] || fail "a KILL-forced expiry did not report 124 (rc=$rc)"
  [ "$elapsed" -ge 3 ] || fail "a TERM-ignoring command ended before bound plus grace (${elapsed}s): the grace was skipped"
  [ "$elapsed" -lt 20 ] || fail "a TERM-ignoring command was not killed after the grace (${elapsed}s)"
  pid=$(cat "$dir/pid")
  ! kill -0 "$pid" 2>/dev/null || fail "the TERM-ignoring command survived the KILL"
  pass "fm_exec_timed kills a TERM-ignoring command once the grace has passed"
}

# The bounded command sits where the plain call sat: the calling subshell is
# replaced by the bounding process, whose child the command is. This holds for
# whichever mechanism the host selects, and for the perl watchdog explicitly.
test_the_bound_replaces_the_calling_shell() {
  local dir path caller parent
  dir="$TMP_ROOT/replace"
  mkdir -p "$dir"
  for path in "$PATH" "$PERL_ONLY"; do
    rm -f "$dir/caller" "$dir/parent"
    (
      . "$ROOT/bin/fm-timeout-lib.sh"
      perl -e 'print getppid(), "\n"' > "$dir/caller"
      PATH=$path fm_exec_timed 5 1 bash -c 'echo "$PPID" > "$1"' _ "$dir/parent"
    ) || fail "the bounded probe failed under PATH=$path"
    caller=$(cat "$dir/caller")
    parent=$(cat "$dir/parent")
    [ "$caller" = "$parent" ] \
      || fail "the command's parent $parent is not the replaced caller $caller under PATH=$path"
  done
  pass "fm_exec_timed replaces the calling shell instead of wrapping it"
}

# The regression a direct-child watchdog had: the command dies at the bound
# but a descendant that ignores TERM keeps the captured output open, so the
# caller waits for the descendant instead of the bound.
test_a_descendant_holding_the_output_cannot_outlast_the_bound() {
  local dir out rc=0 started elapsed pid
  dir="$TMP_ROOT/descendant"
  mkdir -p "$dir"
  started=$SECONDS
  # The positional parameter belongs to the bounded shell.
  # shellcheck disable=SC2016
  out=$(exec_timed "$PERL_ONLY" 1 30 bash -c '
    ( trap "" TERM; exec sleep 300 ) &
    echo $! > "$1"
    wait
  ' _ "$dir/pid") || rc=$?
  elapsed=$((SECONDS - started))
  [ "$rc" -eq 124 ] || fail "an expired bound did not report 124 (rc=$rc)"
  [ "$elapsed" -lt 15 ] \
    || fail "a TERM-ignoring descendant held the captured output for ${elapsed}s past a 1s bound"
  pid=$(cat "$dir/pid")
  ! kill -0 "$pid" 2>/dev/null || fail "the TERM-ignoring descendant survived the bound"
  pass "fm_exec_timed reaps a descendant that would otherwise hold the output past the bound"
}

# A TERM delivered to the bounding process itself - a harness tearing down a
# hook, an operator stopping the caller - reaches the command, and a command
# that then exits on its own reports its own status, not the bound's.
test_a_signal_to_the_bounding_process_reaches_the_command() {
  local dir watchdog rc=0
  dir="$TMP_ROOT/forward"
  mkdir -p "$dir"
  # Backgrounded directly, the subshell's pid is the watchdog it becomes.
  # The positional parameters belong to the bounded shell.
  # shellcheck disable=SC2016
  (
    . "$ROOT/bin/fm-timeout-lib.sh"
    # shellcheck disable=SC2030 # The perl-only PATH is meant to stay inside this subshell.
    PATH=$PERL_ONLY
    fm_exec_timed 60 30 bash -c '
      trap "echo forwarded > \"\$2\"; exit 3" TERM
      echo $$ > "$1"
      while :; do sleep 0.1; done
    ' _ "$dir/pid" "$dir/term"
  ) 2>/dev/null &
  watchdog=$!
  wait_for_file "$dir/pid"
  kill -TERM "$watchdog" || fail "could not signal the bounding process"
  wait "$watchdog" || rc=$?
  [ "$(cat "$dir/term" 2>/dev/null)" = forwarded ] || fail "the TERM never reached the bounded command"
  [ "$rc" -eq 3 ] || fail "a forwarded TERM did not report the command's own status (rc=$rc)"
  pass "fm_exec_timed forwards a TERM it receives to the bounded command"
}

# A caller that names its owner before launching the watchdog is watched even
# when that owner died while the watchdog was still starting: the watchdog's
# parent is then not the named owner, so the escalation starts at once rather
# than at the bound.
test_a_named_owner_that_is_gone_ends_the_command() {
  local dir gone rc=0 started elapsed pid
  dir="$TMP_ROOT/owner"
  mkdir -p "$dir"
  sleep 0 &
  gone=$!
  wait "$gone" 2>/dev/null || true
  started=$SECONDS
  (
    . "$ROOT/bin/fm-timeout-lib.sh"
    PATH=$PERL_ONLY FM_EXEC_TIMED_OWNER_PID=$gone \
      fm_exec_timed 60 1 bash -c 'echo $$ > "$1"; exec sleep 300' _ "$dir/pid"
  ) || rc=$?
  elapsed=$((SECONDS - started))
  [ "$elapsed" -lt 15 ] || fail "a watchdog whose named owner was gone ran to its bound (${elapsed}s)"
  [ "$rc" -ne 0 ] || fail "a command ended by its owner's death reported success"
  if [ -s "$dir/pid" ]; then
    pid=$(cat "$dir/pid")
    ! kill -0 "$pid" 2>/dev/null || fail "the bounded command outlived its named owner"
  fi
  pass "fm_exec_timed ends the command when its named owner is already gone"
}

# With no named owner the calling script is captured before the watchdog
# starts, so a script that dies while its subshell is still on the way into
# fm_exec_timed - the watchdog then starts already reparented - is still
# detected instead of leaving the command running to its bound.
test_an_owner_that_dies_during_startup_ends_the_command() {
  local dir watchdog started pid
  dir="$TMP_ROOT/startup-owner"
  mkdir -p "$dir"
  # shellcheck disable=SC2016
  PATH=$PERL_ONLY bash -c '
    . "$1/bin/fm-timeout-lib.sh"
    (
      perl -e "print getppid(), qq(\\n)" > "$2/watchdog"
      while kill -0 "$$" 2>/dev/null; do sleep 0.05; done
      fm_exec_timed 60 1 bash -c "echo \$\$ > \"\$1\"; exec sleep 300" _ "$2/pid"
    ) >/dev/null 2>&1 &
    exit 0
  ' _ "$ROOT" "$dir"
  wait_for_file "$dir/watchdog"
  watchdog=$(cat "$dir/watchdog")
  started=$SECONDS
  while kill -0 "$watchdog" 2>/dev/null; do
    if [ "$((SECONDS - started))" -ge 15 ]; then
      if [ -s "$dir/pid" ]; then
        pid=$(cat "$dir/pid")
        kill -KILL -- "-$pid" 2>/dev/null || true
      fi
      kill -KILL "$watchdog" 2>/dev/null || true
      fail "a watchdog whose owner died during startup ran on toward its bound"
    fi
    sleep 0.02
  done
  pass "fm_exec_timed ends the command when its owner dies during watchdog startup"
}

# A top-level calling shell has its own PID in $$, unlike a Bash subshell.
# Capture its parent before exec: that parent can exit while the top-level
# shell is still on its way into the watchdog.
test_a_top_level_parent_that_dies_during_startup_ends_the_command() {
  local dir watchdog started pid
  dir="$TMP_ROOT/top-level-parent"
  mkdir -p "$dir"
  PATH=$PERL_ONLY bash -c '
    bash -c '\''
      . "$1/bin/fm-timeout-lib.sh"
      echo "$$" > "$2/watchdog"
      while kill -0 "$PPID" 2>/dev/null; do sleep 0.05; done
      fm_exec_timed 60 1 bash -c "echo \$\$ > \"\$1\"; exec sleep 300" _ "$2/pid"
    '\'' _ "$1" "$2" >/dev/null 2>&1 &
    while [ ! -s "$2/watchdog" ]; do sleep 0.02; done
    exit 0
  ' _ "$ROOT" "$dir"
  wait_for_file "$dir/watchdog"
  watchdog=$(cat "$dir/watchdog")
  started=$SECONDS
  while kill -0 "$watchdog" 2>/dev/null; do
    if [ "$((SECONDS - started))" -ge 15 ]; then
      if [ -s "$dir/pid" ]; then
        pid=$(cat "$dir/pid")
        kill -KILL -- "-$pid" 2>/dev/null || true
      fi
      kill -KILL "$watchdog" 2>/dev/null || true
      fail "top-level watchdog lost its pre-exec parent and ran toward its bound"
    fi
    sleep 0.02
  done
  pass "fm_exec_timed preserves a top-level shell's parent across exec startup"
}

# perl is preferred whenever it exists, because only its watchdog can reap a
# leftover descendant after replacing the caller.
test_perl_is_preferred_over_timeout() {
  local dir out
  dir="$TMP_ROOT/prefer"
  mkdir -p "$dir/bin"
  for tool in perl bash; do
    ln -s "$(command -v "$tool")" "$dir/bin/$tool"
  done
  printf '#!/bin/sh\necho timeout-used > "%s"\nexit 99\n' "$dir/timeout-used" > "$dir/bin/timeout"
  chmod +x "$dir/bin/timeout"
  out=$(exec_timed "$dir/bin" 5 1 bash -c 'echo ran') || fail "the bounded call failed: $out"
  [ "$out" = ran ] || fail "the bounded call printed '$out'"
  [ ! -e "$dir/timeout-used" ] || fail "fm_exec_timed used timeout although perl was available"
  pass "fm_exec_timed prefers its perl watchdog over timeout"
}

test_refuses_rather_than_running_unbounded() {
  local dir out rc=0
  dir="$TMP_ROOT/unboundable"
  mkdir -p "$dir/bin"
  ln -s "$(command -v bash)" "$dir/bin/bash"
  out=$(exec_timed "$dir/bin" 5 1 bash -c ': > "$1"' _ "$dir/ran" 2>&1) || rc=$?
  [ "$rc" -eq 127 ] || fail "fm_exec_timed ran with nothing to bound it (rc=$rc)"
  assert_contains "$out" "cannot bound bash within 5s" "the refusal did not say what it could not bound"
  [ ! -e "$dir/ran" ] || fail "the command ran although nothing could bound it"
  pass "fm_exec_timed refuses instead of running unbounded when no mechanism exists"
}

test_rejects_malformed_bounds_before_running_anything() {
  local dir out rc
  dir="$TMP_ROOT/malformed"
  mkdir -p "$dir"
  for args in '0 1' '5 0' '05 1' '5 x' '' '5'; do
    rc=0
    # shellcheck disable=SC2086 # deliberate splitting of the bound pair
    out=$(exec_timed "$PERL_ONLY" $args bash -c ': > "$1"' _ "$dir/ran" 2>&1) || rc=$?
    [ "$rc" -eq 125 ] || fail "bounds '$args' were not rejected (rc=$rc: $out)"
    [ ! -e "$dir/ran" ] || fail "bounds '$args' still ran the command"
  done
  rc=0
  out=$(exec_timed "$PERL_ONLY" 5 1 2>&1) || rc=$?
  [ "$rc" -eq 125 ] || fail "a call with no command was not rejected (rc=$rc: $out)"
  assert_contains "$out" "usage: fm_exec_timed" "the rejection did not print the usage"
  pass "fm_exec_timed rejects a zero, padded, non-numeric, or missing bound and a missing command"
}

test_gnu_timeout_kills_a_term_ignoring_command_after_the_grace() {
  local dir fb rc=0 started elapsed verdict
  if ! command -v timeout >/dev/null 2>&1; then
    pass "fm_exec_timed's GNU timeout fallback (skipped: no timeout binary on this host)"
    return 0
  fi
  dir="$TMP_ROOT/gnu"
  fb="$dir/bin"
  mkdir -p "$fb"
  # No perl here, so the call falls back to GNU timeout.
  for tool in timeout bash sleep; do
    ln -s "$(command -v "$tool")" "$fb/$tool"
  done
  started=$SECONDS
  exec_timed "$fb" 1 2 bash -c 'trap "" TERM; exec sleep 300' || rc=$?
  elapsed=$((SECONDS - started))
  verdict=$( . "$ROOT/bin/fm-timeout-lib.sh"; fm_timed_out "$rc" && echo expired)
  [ "$verdict" = expired ] || fail "the GNU path's expiry status $rc is not a timed-out status"
  [ "$elapsed" -ge 3 ] || fail "the GNU path ended a TERM-ignoring command before bound plus grace (${elapsed}s)"
  [ "$elapsed" -lt 20 ] || fail "the GNU path did not kill a TERM-ignoring command after the grace (${elapsed}s)"
  pass "fm_exec_timed's GNU timeout fallback kills a TERM-ignoring command once the grace has passed"
}

# fm_run_timed's own status wrapper dies at the bound's TERM at once, while the
# command it runs is still in its TERM trap. A test suite sweeping its detached
# listeners there must get the grace, not an immediate KILL of the group.
test_run_timed_lets_a_term_trap_finish_within_the_grace() {
  local dir rc=0
  if ! command -v timeout >/dev/null 2>&1; then
    pass "fm_run_timed TERM-trap grace (skipped: no timeout binary on this host)"
    return 0
  fi
  dir="$TMP_ROOT/run-grace"
  mkdir -p "$dir"
  (
    . "$ROOT/bin/fm-timeout-lib.sh"
    FM_TIMEOUT_WAIT_CLEANUP=1 FM_TIMEOUT_GRACE=10 fm_run_timed 1 bash -c \
      'trap "sleep 2; touch \"\$1/cleaned\"; exit 143" TERM; sleep 300 & wait' _ "$dir"
  ) || rc=$?
  [ "$rc" -eq 124 ] || fail "a bounded command that cleaned up on TERM did not report the bound (rc=$rc)"
  [ -e "$dir/cleaned" ] || fail "fm_run_timed killed the command's TERM cleanup before the grace"
  pass "fm_run_timed lets a TERM trap finish within the grace before killing the group"
}

test_scratch_owner_missing_fields_fail_closed_quietly() {
  [ -r "/proc/$$/stat" ] || { pass "scratch owner identity remains unknown without Linux process data"; return; }
  local tool fake marker output rc
  marker="$TMP_ROOT/owner-marker"
  : > "$marker"
  for tool in getconf stat awk; do
    fake="$TMP_ROOT/missing-$tool"
    mkdir -p "$fake"
    printf '#!/bin/sh\nexit 0\n' > "$fake/$tool"
    chmod +x "$fake/$tool"
    rc=0
    output=$( . "$ROOT/bin/fm-timeout-lib.sh"; PATH="$fake:$TEST_ORIGINAL_PATH" fm_scratch_owner_gone "$$" "$marker" 2>&1 ) || rc=$?
    [ "$rc" -eq 1 ] || fail "missing $tool data must leave the owner unknown (rc=$rc, output=$output)"
    [ -z "$output" ] || fail "missing $tool data must not print an error: $output"
    [ -e "$marker" ] || fail "the live owner's scratch was removed"
  done
  pass "missing process identity data leaves a live owner unknown without errors"
}

test_scratch_sweep_frees_only_scratch_of_ended_owners() {
  local dir="$TMP_ROOT/sweep" live dead
  mkdir -p "$dir"
  sleep 30 & live=$!
  bash -c 'exit 0' & dead=$!
  wait "$dead"
  : > "$dir/fm-x.$live.aaaaaa"
  mkdir "$dir/fm-x.$dead.bbbbbb"
  : > "$dir/fm-x.cccccc"
  : > "$dir/fm-x.dddddd"
  touch -t 202001010000 "$dir/fm-x.dddddd"
  ( . "$ROOT/bin/fm-timeout-lib.sh"; fm_scratch_sweep "$dir" fm-x )
  kill "$live" 2>/dev/null; wait "$live" 2>/dev/null
  [ -e "$dir/fm-x.$live.aaaaaa" ] || fail 'scratch of a live owner was removed'
  [ ! -e "$dir/fm-x.$dead.bbbbbb" ] || fail 'scratch of an ended owner was kept'
  [ -e "$dir/fm-x.cccccc" ] || fail 'fresh scratch without an owner was removed'
  [ ! -e "$dir/fm-x.dddddd" ] || fail 'day-old scratch without an owner was kept'
  pass 'fm_scratch_sweep frees only scratch whose owner ended, and ownerless scratch after a day'
}

test_timed_out_names_exactly_the_bound_statuses() {
  local status verdict
  for status in 124 137 0 1 125 127 143 ''; do
    verdict=$( . "$ROOT/bin/fm-timeout-lib.sh"; if fm_timed_out "$status"; then echo yes; else echo no; fi)
    case "$status" in
      124|137) [ "$verdict" = yes ] || fail "status '$status' was not read as the bound" ;;
      *) [ "$verdict" = no ] || fail "status '$status' was misread as the bound" ;;
    esac
  done
  pass "fm_timed_out accepts 124 and 137 and nothing else"
}

test_run_timed_reports_the_bound_when_the_wrapper_records_a_signal_death() {
  local rc=0
  run_timed 5 bash -c 'kill -TERM $$' || rc=$?
  [ "$rc" -eq 124 ] || fail "a bound-killed read leaked the signal death as its own status (rc=$rc)"
  pass 'fm_run_timed reports 124 when the bound TERMs a read whose wrapper recorded 143'
}

test_run_timed_passes_a_natural_exit_through_a_fired_bound() {
  local out rc=0
  out=$(run_timed 5 bash -c 'echo through') || rc=$?
  [ "$rc" -eq 0 ] || fail "a completed read lost its own status to the fired bound (rc=$rc)"
  [ "$out" = through ] || fail 'a completed read lost its output to the fired bound'
  pass 'fm_run_timed passes a natural exit through when the bound fired after completion'
}

# An omp shell defines timeout as a builtin, and a function of that name is
# ahead of both the builtin and the executable. command -v reports the name
# and a bare call runs the shadow, which drops the command's stdout and
# replaces its status. gtimeout is shadowed the same way, so a host whose
# external runner is gtimeout is covered without installing one.
test_run_timed_keeps_stdout_and_nonzero_status_when_a_function_shadows_timeout() {
  local out rc=0
  # The functions live in this subshell so they cannot leak into later cases.
  out=$(
    unset FM_TIMEOUT_MECHANISM_OVERRIDE
    # shellcheck disable=SC2329 # Steal a bare timeout invocation; the runner must not call it.
    timeout() { echo shadowed-timeout; return 0; }
    # shellcheck disable=SC2329 # Steal a bare gtimeout invocation; the runner must not call it.
    gtimeout() { echo shadowed-gtimeout; return 0; }
    . "$ROOT/bin/fm-timeout-lib.sh"
    fm_run_timed 5 bash -c 'echo hello-stdout; exit 7'
  ) || rc=$?
  [ "$rc" -eq 7 ] || fail "a function shadowing timeout changed the command status (rc=$rc out=$out)"
  [ "$out" = hello-stdout ] || fail "a function shadowing timeout changed the command stdout (rc=$rc out=$out)"
  pass "fm_run_timed keeps stdout and nonzero status when a function shadows timeout"
}

# Every lookup forks; a sweep of sixty tasks once paid five per bounded call.
# The runner is looked up once per PATH and again only when it stops being
# executable or PATH changes.
test_run_timed_looks_up_its_runner_once_per_path() {
  command -v timeout >/dev/null 2>&1 || command -v gtimeout >/dev/null 2>&1 ||
    { pass "skip: no timeout or gtimeout on this host (the lookup is external-runner only)"; return 0; }
  local lookups="$TMP_ROOT/runner-lookups" shim="$TMP_ROOT/runner-shim" out rc=0 real
  real=$(type -P timeout || type -P gtimeout)
  mkdir -p "$shim"
  : > "$lookups"
  out=$(
    unset FM_TIMEOUT_MECHANISM_OVERRIDE
    # shellcheck disable=SC2329 # Counts every runner lookup, including those in subshells.
    type() { printf '%s\n' "$*" >> "$lookups"; builtin type "$@"; }
    . "$ROOT/bin/fm-timeout-lib.sh"
    for i in 1 2 3 4 5; do fm_run_timed 5 bash -c "echo run$i" || exit 1; done
    [ "$(grep -c . "$lookups")" -eq 1 ] || { echo "first PATH looked up $(grep -c . "$lookups") times"; exit 1; }
    ln -s "$real" "$shim/${real##*/}"
    # shellcheck disable=SC2030,SC2031 # The new PATH is meant to stay inside this case's subshell.
    PATH="$shim:$PATH"
    fm_run_timed 5 true || exit 1
    [ "$_FM_TIMEOUT_PATH" = "$shim/${real##*/}" ] || { echo "a new PATH kept runner $_FM_TIMEOUT_PATH"; exit 1; }
    rm -f -- "$shim/${real##*/}"
    fm_run_timed 5 bash -c 'echo after-removal; exit 3'
  ) || rc=$?
  [ "$rc" -eq 3 ] || fail "the runner lookup was not kept per PATH (rc=$rc out=$out)"
  [ "$(printf '%s\n' "$out" | tail -1)" = after-removal ] || fail "a removed runner was still used (out=$out)"
  [ "$(grep -c . "$lookups")" -le 4 ] || fail "runner looked up $(grep -c . "$lookups") times for three PATH states"
  pass "fm_run_timed looks up its runner once per PATH and again when it stops being executable"
}

test_load_scaled_seconds_stretches_a_default_bound_with_host_load() {
  local got
  (
    . "$ROOT/bin/fm-timeout-lib.sh"
    for case in "0.50 4:60" "4.00 4:60" "4.01 4:120" "9.00 4:180" "40.00 4:240" "7.30 1:240" "x 4:60"; do
      sample=${case%%:*} want=${case##*:}
      got=$(FM_LOAD_SCALE_SAMPLE=$sample fm_load_scaled_seconds 60)
      [ "$got" = "$want" ] || { echo "load sample '$sample': got $got want $want" >&2; exit 1; }
    done
  ) || fail "fm_load_scaled_seconds did not scale by load as specified"
  got=$(. "$ROOT/bin/fm-timeout-lib.sh"; FM_LOAD_SCALE_SAMPLE='40.00 4' fm_load_scaled_seconds abc)
  [ "$got" = abc ] || fail "a non-numeric base must pass through unchanged (got $got)"
  pass "fm_load_scaled_seconds scales a bound by load between 1x and 4x and falls back to the base"
}

test_load_scaled_seconds_stretches_a_default_bound_with_host_load
test_passes_the_command_status_and_output_through
test_system_bash_preserves_completion_and_signal_statuses
test_bash_deadline_keeps_its_clock_separate_from_the_command() (
  local shim="$TMP_ROOT/instant-polls" rc=0
  mkdir "$shim"
  cat > "$shim/sleep" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$POLL_LOG"
SH
  chmod +x "$shim/sleep"
  PATH="$shim:$TEST_ORIGINAL_PATH"
  export POLL_LOG="$TMP_ROOT/polls" FM_TIMEOUT_MECHANISM_OVERRIDE=bash
  . "$ROOT/bin/fm-timeout-lib.sh"
  # A preflight poll already resolved this helper in the parent shell.
  sleep 0.01
  : > "$POLL_LOG"
  fm_run_timed 5 bash -c 'sleep 0.1; /bin/sleep 0.2; exit 7' || rc=$?
  [ "$rc" -eq 7 ] || fail "a command-local poll skipped the watchdog deadline (status $rc)"
  [ "$(cat "$POLL_LOG")" = 0.1 ] || fail 'the watchdog used the command-local timer'
  rc=0
  fm_run_timed 1 bash -c 'exec /bin/sleep 15' || rc=$?
  [ "$rc" -eq 124 ] || fail "the real Bash deadline did not fire (status $rc)"
  [ "$(cat "$POLL_LOG")" = 0.1 ] || fail 'the watchdog grace period used the command-local timer'
  pass 'the Bash deadline and grace use a system clock while the child retains its own tools'
)

if [ "${FM_TEST_ONLY:-}" = bash-deadline ]; then
  test_bash_deadline_keeps_its_clock_separate_from_the_command
  exit $?
fi
test_bash_deadline_keeps_its_clock_separate_from_the_command
test_run_timed_reports_the_bound_when_the_wrapper_records_a_signal_death
test_run_timed_passes_a_natural_exit_through_a_fired_bound
test_run_timed_keeps_stdout_and_nonzero_status_when_a_function_shadows_timeout
test_run_timed_looks_up_its_runner_once_per_path
test_term_ends_a_cooperative_command_at_the_bound
test_kill_ends_a_term_ignoring_command_after_the_grace
test_the_bound_replaces_the_calling_shell
test_a_descendant_holding_the_output_cannot_outlast_the_bound
test_a_signal_to_the_bounding_process_reaches_the_command
test_a_named_owner_that_is_gone_ends_the_command
test_an_owner_that_dies_during_startup_ends_the_command
test_a_top_level_parent_that_dies_during_startup_ends_the_command
test_perl_is_preferred_over_timeout
test_refuses_rather_than_running_unbounded
test_rejects_malformed_bounds_before_running_anything
test_gnu_timeout_kills_a_term_ignoring_command_after_the_grace
test_timed_out_names_exactly_the_bound_statuses
test_scratch_owner_missing_fields_fail_closed_quietly
test_scratch_sweep_frees_only_scratch_of_ended_owners
test_run_timed_lets_a_term_trap_finish_within_the_grace
