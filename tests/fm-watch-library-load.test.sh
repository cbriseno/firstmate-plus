#!/usr/bin/env bash
# Loading the watcher's libraries resolves each library's own directory with
# shell parameter expansion, not a dirname process. The watcher sources these
# libraries on every start, and a live fleet restarts and re-stages it often
# enough that one exec per library preamble became a measurable share of its
# process churn. These tests load the watcher with a dirname that records
# every call, and check that the libraries still find their siblings when
# they are sourced through a relative path or through a symlinked directory.
# shellcheck disable=SC2016 # each script below runs in the spawned shell
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-library-load)
trap 'fm_test_remove_tree "$TMP_ROOT"' EXIT

STUB="$TMP_ROOT/stub"
CALLS="$TMP_ROOT/dirname-calls"
mkdir -p "$STUB"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s"\nexit 97\n' "$CALLS" > "$STUB/dirname"
chmod 700 "$STUB/dirname"

make_home() {
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/config" "$home/data"
  printf '%s\n' "$home"
}

# Run <script> in a shell started in <cwd> for <home>, with the recording
# dirname first on PATH; <arg0> is the script's $0.
in_shell() { # <home> <cwd> <script> [arg0]
  local home=$1
  (cd "$2" && FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_DATA_OVERRIDE="$home/data" FM_DIAGNOSTICS=0 PATH="$STUB:$PATH" bash -c "$3" "${4:-bash}")
}

test_watcher_load_runs_no_dirname() {
  local home out
  home=$(make_home load)
  : > "$CALLS"
  out=$(in_shell "$home" "$TMP_ROOT" '. "$0/bin/fm-watch.sh" && declare -F handle_push_transition >/dev/null && echo loaded' "$ROOT" 2>&1) \
    || fail "loading the watcher failed with dirname unavailable: $out"
  assert_contains "$out" "loaded" "loading the watcher did not define its handlers"
  [ ! -s "$CALLS" ] || fail "loading the watcher ran dirname: $(cat "$CALLS")"
  pass "loading the watcher resolves its library directories without dirname"
}

# A relative BASH_SOURCE has no directory part when the library is sourced
# from its own directory; the libraries must then resolve to that directory.
test_relative_source_resolves_library_dir() {
  local home out lib
  home=$(make_home relative)
  for lib in fm-task-inbox-lib.sh fm-merge-outcome-lib.sh fm-secondmate-liveness-lib.sh fm-backend.sh; do
    : > "$CALLS"
    out=$(in_shell "$home" "$ROOT/bin" ". ./$lib && . $lib && echo \"\$PWD\" && echo sourced" 2>&1) \
      || fail "$lib could not be sourced from its own directory: $out"
    assert_contains "$out" "sourced" "$lib did not finish loading from its own directory"
    [ ! -s "$CALLS" ] || fail "$lib ran dirname when sourced relatively: $(cat "$CALLS")"
  done
  out=$(in_shell "$home" "$ROOT" '. bin/fm-backend.sh && printf "%s\n" "$FM_BACKEND_LIB_DIR"' 2>&1) \
    || fail "fm-backend.sh could not be sourced through bin/: $out"
  [ "$out" = "$ROOT/bin" ] || fail "fm-backend.sh resolved bin/ to '$out', not '$ROOT/bin'"
  pass "libraries sourced through a relative path resolve their own directory"
}

# The secondmate liveness library keeps the physical directory of a
# symlinked bin, as it did when it ran dirname and pwd -P.
test_symlinked_bin_resolves_physical_dir() {
  local home out link
  home=$(make_home symlink)
  link="$TMP_ROOT/linked-bin"
  ln -s "$ROOT/bin" "$link"
  : > "$CALLS"
  out=$(in_shell "$home" "$TMP_ROOT" '. "$0/fm-secondmate-liveness-lib.sh" && printf "%s\n" "$FM_SM_LIVE_LIB_DIR"' "$link" 2>&1) \
    || fail "the liveness library could not be sourced through a symlinked bin: $out"
  [ "$out" = "$(cd -P "$ROOT/bin" && pwd -P)" ] \
    || fail "the liveness library resolved a symlinked bin to '$out'"
  [ ! -s "$CALLS" ] || fail "the liveness library ran dirname: $(cat "$CALLS")"
  pass "a symlinked bin resolves to its physical directory"
}

test_watcher_load_runs_no_dirname
test_relative_source_resolves_library_dir
test_symlinked_bin_resolves_physical_dir
