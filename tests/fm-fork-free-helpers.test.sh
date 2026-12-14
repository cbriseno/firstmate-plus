#!/usr/bin/env bash
# tests/fm-fork-free-helpers.test.sh - the pure-bash stand-ins that the
# watcher, drain, and lock paths use instead of forking small external
# commands every cycle. Each case compares the helper with the command it
# replaces on the same input, under every available Bash (stock macOS
# /bin/bash 3.2 included) and under both the C and a UTF-8 locale, so an edge
# case where the two disagree fails here instead of drifting silently.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-fork-free-helpers)

# Every distinct Bash this host offers: the running one, stock /bin/bash, and
# whatever `bash` resolves to on PATH.
test_interpreters() {
  local seen='' candidate version
  for candidate in "${BASH:-bash}" /bin/bash "$(command -v bash 2>/dev/null || true)"; do
    [ -n "$candidate" ] && [ -x "$candidate" ] || continue
    # shellcheck disable=SC2016 # Expanded by the candidate interpreter.
    version=$("$candidate" -c 'printf "%s" "$BASH_VERSION"' 2>/dev/null) || continue
    case " $seen " in *" $version "*) continue ;; esac
    seen="$seen $version"
    printf '%s\n' "$candidate"
  done
}

test_locales() {
  printf '%s\n' C
  if locale -a 2>/dev/null | grep -qx 'C.UTF-8'; then
    printf '%s\n' C.UTF-8
  elif locale -a 2>/dev/null | grep -qx 'en_US.UTF-8'; then
    printf '%s\n' en_US.UTF-8
  fi
}

# Run <script> under every interpreter and locale; any output is a mismatch
# report and fails the case.
run_everywhere() {  # <label> <script> [args...]
  local label=$1 script=$2 interpreter loc out
  shift 2
  while IFS= read -r interpreter; do
    while IFS= read -r loc; do
      out=$(LC_ALL=$loc FM_STATE_OVERRIDE="$TMP_ROOT/state" "$interpreter" "$script" "$ROOT" "$@" 2>&1) \
        || fail "$label failed under $interpreter ($loc): $out"
      [ -z "$out" ] || fail "$label differs under $interpreter ($loc):"$'\n'"$out"
    done < <(test_locales)
  done < <(test_interpreters)
}

test_path_helpers_match_dirname_and_basename() {
  local script="$TMP_ROOT/paths.sh" cases="$TMP_ROOT/path-cases"
  # NUL-separated so paths may carry newlines.
  printf '%s\0' '' / // /// a a/ a// /a /a/ //a a/b a/b/ a//b //a//b/ . .. ./ ../x \
    'a b/c d' 'a/-x' $'a\n/b' $'a/b\n' $'x\n' $'a/b\n\n' $'a\n' $'\n' $'/\n' $'a/\n/' \
    'state/crew.status' '/abs/state/.seen-x' 'x.y.z/.status' '*/?' 'a/[b]' \
    $'caf\xc3\xa9/\xc3\xbc.status' $'\xff\xfe/\xc3.x' $'a/\xff/' > "$cases"
  cat > "$script" <<'SH'
. "$1/bin/fm-wake-lib.sh"
while IFS= read -r -d '' p; do
  fm_dirname_to got "$p"
  want=$(dirname -- "$p")
  [ "$got" = "$want" ] || printf 'dirname %q: helper %q, command %q\n' "$p" "$got" "$want"
  fm_basename_to got "$p"
  want=$(basename -- "$p")
  [ "$got" = "$want" ] || printf 'basename %q: helper %q, command %q\n' "$p" "$got" "$want"
done < "$2"
SH
  run_everywhere "path helpers" "$script" "$cases"
  pass "fm_dirname_to and fm_basename_to match dirname and basename on every edge case"
}

test_epoch_helper_matches_date_and_never_forks_more() {
  local script="$TMP_ROOT/epoch.sh" shim="$TMP_ROOT/epoch-shim" log="$TMP_ROOT/epoch-date.log"
  mkdir -p "$shim"
  cat > "$shim/date" <<SH
#!/bin/sh
printf 'date\n' >> "$log"
exec $(command -v date) "\$@"
SH
  chmod +x "$shim/date"
  # shellcheck disable=SC2016 # Expanded by the child shell.
  printf '%s\n' '. "$1/bin/fm-wake-lib.sh"' \
    'PATH="$2:$PATH"' \
    ': > "$3"' \
    'before=$(/bin/date +%s)' \
    'fm_epoch_seconds_to now' \
    'after=$(/bin/date +%s)' \
    'case "$now" in ""|*[!0-9]*) printf "not epoch seconds: %q\n" "$now" ;; esac' \
    '[ "$now" -ge "$before" ] && [ "$now" -le "$after" ] || printf "%s outside [%s, %s]\n" "$now" "$before" "$after"' \
    'forks=$(grep -c . "$3" || true)' \
    'if [ "${BASH_VERSINFO[0]}" -gt 4 ] || { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -ge 2 ]; }; then' \
    '  [ "$forks" -eq 0 ] || printf "bash %s ran date %s times\n" "$BASH_VERSION" "$forks"' \
    'else' \
    '  [ "$forks" -eq 1 ] || printf "bash %s ran date %s times, not exactly once\n" "$BASH_VERSION" "$forks"' \
    'fi' > "$script"
  run_everywhere "epoch helper" "$script" "$shim" "$log"
  pass "fm_epoch_seconds_to reads the clock like date +%s and forks date at most as often"
}

test_signal_seen_path_and_lock_abs_path_are_unchanged() {
  local script="$TMP_ROOT/seen.sh" dir="$TMP_ROOT/lockdir"
  mkdir -p "$dir/sub" "$TMP_ROOT/state"
  cat > "$script" <<'SH'
. "$1/bin/fm-wake-lib.sh"
state=$2
for f in "$state/crew.status" "$state/a.b.c.status" "state/x.status" ".status" \
  "$state/crew.turn-ended" "$state/dir/" "x" "a.b/" "/" "$state/q.status.bak"; do
  got=$(fm_wake_signal_seen_path "$state" "$f")
  case "$f" in
    *.status)
      task=$(basename "$f"); task=${task%.status}
      want=$(printf '%s/.seen-%s' "$state" "$(printf '%s.status' "$task" | tr '.' '_')")
      ;;
    *) want=$(printf '%s/.seen-%s' "$state" "$(basename "$f" | tr '.' '_')") ;;
  esac
  [ "$got" = "$want" ] || printf 'seen path %q: helper %q, commands %q\n' "$f" "$got" "$want"
done
cd "$3" || exit 1
for p in "$3/x.lock" "$3/sub/x.lock" "$3//sub//x.lock" "sub/x.lock" "x.lock" "sub/x.lock/" "./sub/../x.lock"; do
  got=$(fm_lock_abs_path "$p")
  want="$(cd "$(dirname "$p")" && pwd -P)/$(basename "$p")"
  [ "$got" = "$want" ] || printf 'lock path %q: helper %q, commands %q\n' "$p" "$got" "$want"
done
SH
  run_everywhere "seen and lock paths" "$script" "$TMP_ROOT/state" "$dir"
  pass "signal seen paths and absolute lock paths are byte-identical to the dirname/basename/tr forms"
}

test_recovery_marker_read_accepts_exactly_one_newline() {
  local script="$TMP_ROOT/marker.sh" cases="$TMP_ROOT/marker-cases"
  mkdir -p "$cases"
  printf 'pending:handling:g1\n' > "$cases/one"
  printf 'pending:handling:g1' > "$cases/unterminated"
  printf 'pending:handling:g1\npending:handling:g2\n' > "$cases/two"
  printf 'pending:handling:g1\ntrailing-partial' > "$cases/partial-second"
  : > "$cases/empty"
  printf '\n' > "$cases/blank"
  printf 'announced:downtime:g\0x\n' > "$cases/nul"
  printf 'acked:handling:g1\r\n' > "$cases/crlf"
  printf 'pending:handling:g1\n\n' > "$cases/blank-second"
  cat > "$script" <<'SH'
. "$1/bin/fm-wake-lib.sh"
for marker in "$2"/*; do
  # The replaced reference: one newline byte by wc -l, then the same token read.
  want=reject
  if [ "$(wc -l < "$marker" | tr -d '[:space:]')" = 1 ] && IFS= read -r line < "$marker"; then
    case "$line" in
      pending:handling:*|pending:downtime:*|announced:handling:*|announced:downtime:*|acked:handling:*|acked:downtime:*)
        case "${line##*:}" in ''|*[!A-Za-z0-9._-]*) ;; *) want="accept:$line" ;; esac ;;
    esac
  fi
  if fm_recovery_marker_read "$marker"; then got="accept:$FM_RECOVERY_MARKER_TOKEN"; else got=reject; fi
  [ "$got" = "$want" ] || printf 'marker %s: helper %q, reference %q\n' "${marker##*/}" "$got" "$want"
done
SH
  run_everywhere "recovery marker read" "$script" "$cases"
  pass "recovery marker reads accept exactly the one-line records wc -l accepted"
}

test_window_to_task_matches_the_meta_pipeline() {
  local script="$TMP_ROOT/window.sh" state="$TMP_ROOT/window-state"
  mkdir -p "$state"
  printf 'window=sess:w1\nbackend=tmux\n' > "$state/alpha.meta"
  printf 'window=old\nwindow=sess:w2\n' > "$state/beta.meta"
  printf 'terminal=term-3\nwindow=\n' > "$state/gamma.meta"
  printf 'window=a=b=c' > "$state/delta.meta"
  printf 'window=sess:w5\r\n' > "$state/eps.meta"
  printf ' window=sess:w6\nwindow= sess:w6 \n' > "$state/zeta.meta"
  printf 'terminal=t7\nterminal=\n' > "$state/eta.meta"
  mkdir -p "$state/dir.meta"
  printf 'window=sess:w9\n' > "$state/theta.meta"
  chmod 000 "$state/theta.meta"
  cat > "$script" <<'SH'
. "$1/bin/fm-classify-lib.sh"
state=$2
reference() {  # the replaced grep | tail -1 | cut -d= -f2- lookup
  local w=$1 meta mw mt t
  for meta in "$state"/*.meta; do
    [ -e "$meta" ] || continue
    mw=$(grep '^window=' "$meta" 2>/dev/null | tail -1 | cut -d= -f2- || true)
    mt=$(grep '^terminal=' "$meta" 2>/dev/null | tail -1 | cut -d= -f2- || true)
    [ "$mw" = "$w" ] || [ "$mt" = "$w" ] || continue
    t=$(basename "$meta"); printf '%s' "${t%.meta}"; return 0
  done
  t="${w##*:}"; t="${t#fm-}"; printf '%s' "$t"
}
for w in sess:w1 old sess:w2 term-3 '' a=b=c a sess:w5 $'sess:w5\r' ' sess:w6 ' sess:w6 t7 sess:w9 sess:fm-fallback-x unknown; do
  got=$(window_to_task "$w" "$state")
  want=$(reference "$w")
  [ "$got" = "$want" ] || printf 'window %q: helper %q, pipeline %q\n' "$w" "$got" "$want"
done
SH
  run_everywhere "window_to_task" "$script" "$state"
  chmod 600 "$state/theta.meta"
  pass "window_to_task resolves every recorded window exactly as the grep/tail/cut pipeline did"
}

test_classify_stat_helpers_read_the_kernel_name_once() {
  local script="$TMP_ROOT/uname.sh" shim="$TMP_ROOT/uname-shim" log="$TMP_ROOT/uname.log" file="$TMP_ROOT/sized"
  mkdir -p "$shim"
  cat > "$shim/uname" <<SH
#!/bin/sh
printf 'uname\n' >> "$log"
exec $(command -v uname) "\$@"
SH
  chmod +x "$shim/uname"
  printf 'caf\303\251 bytes\n' > "$file"
  cat > "$script" <<'SH'
PATH="$2:$PATH"
: > "$3"
. "$1/bin/fm-classify-lib.sh"
for _ in 1 2 3 4 5; do
  size=$(_fm_status_file_size "$4")
  [ "$size" = "$(LC_ALL=C wc -c < "$4" | tr -d ' ')" ] || printf 'size %q\n' "$size"
  mtime=$(_fm_status_file_mtime "$4")
  case "$mtime" in ''|*[!0-9]*) printf 'mtime %q\n' "$mtime" ;; esac
  _fm_open_decisions_file_ident "$4" >/dev/null || printf 'identity unreadable\n'
done
calls=$(grep -c . "$3" || true)
[ "$calls" -eq 1 ] || printf 'uname ran %s times for 15 stat reads\n' "$calls"
SH
  run_everywhere "classify stat helpers" "$script" "$shim" "$log" "$file"
  pass "classify stat helpers resolve the kernel name once per process"
}

test_pid_identity_preserves_binary_arguments() {
  local script="$TMP_ROOT/pid-identity.sh"
  cat > "$script" <<'SH'
. "$1/bin/fm-wake-lib.sh"
export FM_PROC_ROOT_OVERRIDE="$2/proc"
pid=$$
mkdir -p "$FM_PROC_ROOT_OVERRIDE/$pid"
printf '%s\n' "$pid (watcher ) with spaces) S 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 987654 20 21 22" > "$FM_PROC_ROOT_OVERRIDE/$pid/stat"
cmdline="$FM_PROC_ROOT_OVERRIDE/$pid/cmdline"
printf 'bash\0arg\twith\nspaces\0\0\377\303\251\0' > "$cmdline"
hex=$(od -An -v -tx1 "$cmdline" | tr -d '[:space:]')
key=proc-starttime
[ "$(uname -s)" != Linux ] || key=linux-starttime
expected="$key=987654 cmdline-hex=$hex"

log="$2/pid-filter.log"
: > "$log"
od() { printf 'od ran\n' >> "$log"; return 1; }
tr() { printf 'tr ran\n' >> "$log"; return 1; }
fm_pid_identity "$pid" identity >/dev/null || printf 'cannot read binary process identity\n'
[ "${identity:-}" = "$expected" ] || printf 'output variable lost process identity\n'
[ "$(fm_pid_identity "$pid")" = "$expected" ] || printf 'printed identity differs from the legacy encoding\n'
[ ! -s "$log" ] || printf 'process identity still ran the external formatting pipeline\n'

: > "$cmdline"
if fm_pid_identity "$pid" identity; then printf 'an empty command line supplied an identity\n'; fi
FM_PROC_ROOT_OVERRIDE="$2/no-proc"
expected=$(fm_pid_identity "$pid")
fm_pid_identity "$pid" identity >/dev/null || printf 'cannot read portable process identity\n'
[ -n "$expected" ] && [ "${identity:-}" = "$expected" ] || printf 'portable output differs from printed identity\n'
SH
  run_everywhere "pid identity" "$script" "$TMP_ROOT"
  pass "process identity preserves every argument byte without the formatting pipeline and keeps the ps fallback"
}

test_ready_dispatch_reads_owner_without_cat() {
  local script="$TMP_ROOT/ready-owner.sh"
  cat > "$script" <<'SH'
export FM_HOME="$2/ready-home" FM_STATE_OVERRIDE="$2/ready-home/state" FM_DIAGNOSTICS=0
mkdir -p "$FM_HOME/config" "$FM_HOME/data" "$FM_STATE_OVERRIDE/.spawn-opening.lock"
. "$1/bin/fm-watch.sh"

log="$2/ready-owner-cat.log"
: > "$log"
cat() {
  case "$1" in */.spawn-*.lock/pid) printf 'cat ran for %s\n' "$1" >> "$log" ;; esac
  command cat "$@"
}

pid_file="$STATE/.spawn-opening.lock/pid"
if ready_dispatch_in_progress missing; then printf 'absent owner was accepted\n'; fi
printf '%s\n\n' "$$" > "$pid_file"
ready_dispatch_in_progress opening || printf 'live owner with trailing newlines was rejected\n'
printf '%s' "$$" > "$pid_file"
ready_dispatch_in_progress opening || printf 'live owner without a trailing newline was rejected\n'
printf '%s\n%s\n' "$$" "$$" > "$pid_file"
if ready_dispatch_in_progress opening; then printf 'two owner rows were accepted\n'; fi
printf '%s\n' 2147483647 > "$pid_file"
if ready_dispatch_in_progress opening; then printf 'dead owner was accepted\n'; fi

# Publish the native record while the owner check is in flight.
fm_pid_alive() { printf 'kind=ship\n' > "$STATE/opening.meta"; return 1; }
ready_dispatch_in_progress opening || printf 'concurrently published task record was missed\n'
ready_dispatch_in_progress opening || printf 'existing task record was missed\n'
rm -f -- "$STATE/opening.meta"
[ ! -s "$log" ] || printf 'the owner check still forked cat\n'
SH
  run_everywhere "ready dispatch owner" "$script" "$TMP_ROOT"
  pass "ready dispatch recognizes concurrent task records and live owners without cat"
}

test_busy_metadata_classification_without_subshells() {
  local script="$TMP_ROOT/busy-meta.sh"
  cat > "$script" <<'SH'
. "$1/bin/fm-backend.sh"
. "$1/bin/fm-busy-lib.sh"

state="$2/$BASH_VERSION-${LC_ALL:-C}"
meta="$state/activity record.meta"
trace="$state/activity-subshells"
output="$state/activity-result"
mkdir -p "$state"

# Keep the classifier's inputs visible without querying any runtime backend.
fm_busy_classify() { printf '%s\n' "$@"; }
verify() {
  local expected=$1 depth=$BASH_SUBSHELL actual
  : > "$trace"
  set -T
  trap 'if [ "$BASH_SUBSHELL" -gt "$depth" ]; then printf "subshell\n" >> "$trace"; fi' DEBUG
  fm_busy_classify_meta "$meta" activity "$state" 'pane text' observe > "$output"
  trap - DEBUG
  set +T
  actual=$(cat "$output")
  [ "$actual" = "$expected" ] || printf 'metadata verdict %q, wanted %q\n' "$actual" "$expected"
  [ ! -s "$trace" ] || printf 'metadata classification entered a subshell\n'
}

verify 'unknown missing'
printf 'window=fm-activity\nharness=codex\n' > "$meta"
verify "$(printf '%s\n' tmux fm-activity codex activity "$state" 'pane text' observe)"
printf 'backend=tmux\nwindow=old\nharness=grok\nbackend=herdr\nwindow=lab:w9:p1\nharness=claude' > "$meta"
verify "$(printf '%s\n' herdr lab:w9:p1 claude activity "$state" 'pane text' observe)"
printf 'window=old\nwindow=\n' > "$meta"
verify 'unknown no-target'
SH
  run_everywhere "busy metadata classification" "$script" "$TMP_ROOT/busy-meta-state"
  pass "busy classification uses current and legacy metadata without a subshell"
}

test_wedge_reset_skips_absent_markers() {
  local script="$TMP_ROOT/wedge-reset.sh"
  cat > "$script" <<'SH'
export FM_HOME="$2/$BASH_VERSION-${LC_ALL:-C}" FM_DIAGNOSTICS=0
export FM_STATE_OVERRIDE="$FM_HOME/state" FM_CONFIG_OVERRIDE="$FM_HOME/config"
mkdir -p "$FM_STATE_OVERRIDE" "$FM_CONFIG_OVERRIDE" "$FM_HOME/data"
. "$1/bin/fm-watch.sh"

calls="$STATE/rm-calls"
rm() {
  printf '%s\n' 'rm called' >> "$calls"
  command rm "$@"
}

wedge_episode_end pane || printf 'empty episode reset failed\n'
clear_write_tracking pane || printf 'empty write reset failed\n'
[ ! -s "$calls" ] || printf 'empty episode reset launched rm\n'

markers=( "$STATE/.stale-since-pane" "$STATE/.wedge-escalations-pane"
  "$STATE/.wedge-permanent-pane" "$STATE/.wedge-terminal-queued-pane"
  "$STATE/.wedge-rollback-failed-pane" "$STATE/.writing-since-pane"
  "$STATE/.validating-resurfaced-pane" )
for marker in "${markers[@]}"; do
  ln -s absent "$marker" || exit 1
done
wedge_episode_end pane || printf 'legacy episode reset failed\n'
clear_write_tracking pane || printf 'legacy write reset failed\n'
for marker in "${markers[@]}"; do
  [ ! -e "$marker" ] && [ ! -L "$marker" ] || printf 'legacy marker survived: %s\n' "$marker"
done

mkdir "$STATE/.stale-since-pane" || exit 1
if wedge_episode_end pane 2>/dev/null; then
  printf 'episode reset accepted an unremovable marker\n'
fi
SH
  run_everywhere "wedge reset" "$script" "$TMP_ROOT/wedge-reset-state"
  pass "wedge reset preserves cleanup and errors without launching rm for absent markers"
}

if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
else
  test_path_helpers_match_dirname_and_basename
  test_epoch_helper_matches_date_and_never_forks_more
  test_signal_seen_path_and_lock_abs_path_are_unchanged
  test_recovery_marker_read_accepts_exactly_one_newline
  test_window_to_task_matches_the_meta_pipeline
  test_classify_stat_helpers_read_the_kernel_name_once
  test_pid_identity_preserves_binary_arguments
  test_ready_dispatch_reads_owner_without_cat
  test_busy_metadata_classification_without_subshells
  test_wedge_reset_skips_absent_markers
fi
