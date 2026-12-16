# shellcheck shell=bash
# Fused backlog transitions for the scripts that own a task's physical record.
# Usage: . bin/fm-tasks-axi-lib.sh; . bin/fm-backlog-transition-lib.sh
# (this library reads that one's backend gate and never sources it itself, so a
# caller that already sourced it keeps its memoised compatibility verdict).
#
# INVARIANT. In ordinary successful lifecycle state, `state/<id>.meta` exists
# <=> this home's backlog row for <id> is In flight; the one teardown crash
# window is represented by `state/<id>.backlog-close`. The script performing the
# mechanical record change owns the paired backlog transition and runs it in the
# same process, under the per-task meta lock it already holds, before it reports
# success. Nothing else - not a later agent turn, not a printed reminder - is
# load-bearing for the pairing.
#   bin/fm-spawn.sh      meta published => `tasks-axi start`
#   bin/fm-teardown.sh   meta removed => `tasks-axi done`, or `tasks-axi reopen`
#                        with the deliverable recorded when the row is still an
#                        open captain call (bin/fm-captain-hold.sh `open`), so
#                        cleanup never retires the captain's own question
#   bin/fm-bootstrap.sh  replays whatever a crash left behind, THIS HOME ONLY.
# bin/fm-fleet-snapshot.sh's classifier and bin/fm-secondmate-reconcile.sh's
# cross-home nudge stay defense in depth, not the primary mechanism.
#
# SCOPE. fm_backlog_transition_applies is the single gate. It excludes
# secondmates (persistent agents are never backlog items, SUPERVISOR.md section 10),
# homes whose configured backlog backend is manual and markdown homes that keep
# no backlog file. Those return-1 exemptions are never errors; an
# unresolvable configured data directory, a backend resolution error, or
# incompatible tasks-axi instead returns 2 so callers refuse before mutation.
#
# ADDRESSING. Every call runs from the configured data directory's parent so
# that home's `.tasks.toml` supplies the adapter selection, done_keep, and the
# archive path. A markdown backlog also passes `--file <data>/backlog.md` so the
# change lands in the home that owns the task regardless of the caller's working
# directory. A configured non-markdown adapter is addressed by that root alone,
# because `--file` would override the adapter's own workspace path. The parent of
# the data directory is the addressing root rather than FM_HOME, so a home whose
# data directory is relocated keeps its backlog and its archive together. A root
# with no `.tasks.toml` gets tasks-axi's built-in defaults.
# bin/fm-tasks-axi-lib.sh owns backend precedence and configuration failures.
#
# CRASH RECOVERY. Teardown writes `state/<id>.backlog-close` before destructive
# cleanup so it can replay the close if interrupted. It applies the backlog
# transition before retiring the task records, then removes the marker last.
# The writer and replay share one complete-record validator, and teardown stages
# that record before destructive cleanup, so it never publishes or acts on a close
# replay would reject. The validator pins the data path to this home's configured
# root before any recovery mutation, then re-runs exactly that close.
# `tasks-axi done` on an already-closed task backfills links
# without moving the close date, so replay is idempotent. Spawn needs no marker:
# it publishes the meta first, so a crash
# leaves the meta itself as the evidence that the row is owed a start. Once
# launch input may have been delivered, spawn retains that original owner and
# busy generation on failure or unknown outcome until the endpoint is closed.
# A captain-held row uses the same record with a `mode=retain` line: replay then
# records the deliverable and reopens the row instead of closing it, and never
# closes a row that reads as an open captain call. An answer that closes the row
# first applies any supported retained artifact from the validated record, then
# replay simply retires the record.

# Set by fm_backlog_transition_applies for a return-1 exemption.
# shellcheck disable=SC2034 # Output global, read by the sourcing caller.
FM_BACKLOG_TRANSITION_SKIP=
# Set by the mutating helpers when they return non-zero.
FM_BACKLOG_TRANSITION_ERROR=
FM_BACKLOG_ROW_RESULT=
FM_BACKLOG_ROW_STATE=
FM_BACKLOG_ROW_ERROR=
# Set by fm_backlog_row_probe on a found row: the tasks-axi hold kind, empty when
# the row is not held.
# shellcheck disable=SC2034 # Output global, read by the sourcing caller.
FM_BACKLOG_ROW_HOLD_KIND=
# Set by the same probe for artifact eligibility; absent legacy kind stays empty.
FM_BACKLOG_ROW_KIND=
FM_BACKLOG_ROW_CREATED=
# Set by fm_backlog_close_marker_replay: closed | closed_incomplete | retained |
# retained_incomplete | answered | stale | noop.
# shellcheck disable=SC2034 # Output global, read by the sourcing caller.
FM_BACKLOG_CLOSE_REPLAY_RESULT=


# Bounded execution is fm-timeout-lib.sh's alone; source it rather than
# re-deriving a deadline here. It is stateless, so the memoisation reason this
# library does not source fm-tasks-axi-lib.sh does not apply.
# shellcheck source=bin/fm-timeout-lib.sh disable=SC1091
. "$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)/fm-timeout-lib.sh"
# fm-pr-lib.sh owns which URL is a Gerrit change or a GitLab merge request. It
# is functions and empty globals only, so it is sourced once rather than
# re-initialising a caller's parsed identity.
if ! declare -F fm_pr_url_parse >/dev/null 2>&1; then
  # shellcheck source=bin/fm-pr-lib.sh disable=SC1091
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-pr-lib.sh"
fi

# Latched when a row read hits its bound. fm_backlog_row_show runs inside a
# command substitution, so the subshell can READ this latch but cannot set it;
# the callers that capture its status own the write.
FM_BACKLOG_ROW_SHOW_WEDGED=0

# Emit each byte of a value as a decimal number, locale-independently.
# Deliberately perl rather than od: the spawn and teardown lifecycle runs under a
# curated PATH (tests/fm-teardown.test.sh make_path_without_lsof pins that set)
# that excludes od, and a validator that cannot run must never wedge dispatch or
# cleanup. perl is already in that curated set and is already used elsewhere in
# this repo for the same portability reason.
fm_backlog_bytes_of_string() {  # <string>
  perl -e 'print join(" ", unpack("C*", $ARGV[0])), "\n"' -- "$1"
}

fm_backlog_bytes_of_file() {  # <path>
  perl -e 'open(my $f, "<", $ARGV[0]) or exit 1; binmode $f; local $/; my $c = <$f>; $c = "" unless defined $c; print join(" ", unpack("C*", $c)), "\n"' -- "$1"
}

fm_backlog_control_bytes_valid() {  # <allow-newline: 0|1> <od-bytes>
  printf '%s\n' "$2" | awk -v allow_newline="$1" '
    { for (i = 1; i <= NF; i++) if (($i < 32 && !(allow_newline && $i == 10)) || $i == 127) exit 1 }
  '
}

fm_backlog_directory_present() {
  local path=$1 label=$2 check=$1
  while [ "$check" != / ] && [ "${check%/}" != "$check" ]; do
    check=${check%/}
  done
  if [ ! -d "$check" ] || [ -L "$check" ]; then
    FM_BACKLOG_TRANSITION_ERROR="$label is not a real directory at $path"
    return 1
  fi
}

fm_backlog_data_absolute() {
  local data=$1 raw_bytes check
  raw_bytes=$(fm_backlog_bytes_of_string "$data") || return 1
  if ! fm_backlog_control_bytes_valid 0 "$raw_bytes"; then
    printf 'error: data directory contains an invalid control byte\n' >&2
    return 2
  fi
  check=$data
  while [ "$check" != / ] && [ "${check%/}" != "$check" ]; do
    check=${check%/}
  done
  if [ ! -d "$check" ]; then
    FM_BACKLOG_TRANSITION_ERROR="data directory is not a directory at $data"
    return 1
  fi
  if ! data=$(CDPATH='' cd -- "$data" 2>/dev/null && pwd -P); then
    return 1
  fi
  printf '%s\n' "$data"
}

fm_backlog_file() {  # <data-dir>
  local data
  data=$(fm_backlog_data_absolute "$1") || {
    FM_BACKLOG_TRANSITION_ERROR="data directory cannot be resolved: $1"
    return 1
  }
  if [ "$data" = / ]; then
    printf '/backlog.md\n'
  else
    printf '%s/backlog.md\n' "$data"
  fi
}

# The directory a backlog's own `.tasks.toml` is resolved from.
fm_backlog_root() {  # <data-dir>
  local data parent
  data=$(fm_backlog_data_absolute "$1") || {
    FM_BACKLOG_TRANSITION_ERROR="data directory cannot be resolved: $1"
    return 1
  }
  case "$data" in
    */*)
      parent=${data%/*}
      [ -n "$parent" ] || parent=/
      ;;
    *) parent=. ;;
  esac
  printf '%s\n' "$parent"
}

fm_backlog_data_relative() {  # <data-dir>
  local data root
  data=$(fm_backlog_data_absolute "$1") || {
    FM_BACKLOG_TRANSITION_ERROR="data directory cannot be resolved: $1"
    return 1
  }
  root=$(fm_backlog_root "$data") || return 1
  if [ "$data" = "$root" ]; then
    printf '.\n'
    return 0
  fi
  if [ "$root" = / ]; then
    printf '%s\n' "${data#/}"
    return 0
  fi
  case "$data" in
    "$root"/*) printf '%s\n' "${data#"$root"/}" ;;
    *) printf '%s\n' "$data" ;;
  esac
}


# The parent an authorized data directory was named from, kept in the caller's
# own path shape. fm_backlog_record_parent_authorized only applies its FM_HOME
# containment guard to a root that still spells out `$FM_HOME`, so a root
# already resolved through `pwd -P` would skip that guard whenever the data
# directory is a symlink.
fm_backlog_authorized_root() {  # <authorized-data-dir>
  local data=$1 parent
  while [ "$data" != / ] && [ "${data%/}" != "$data" ]; do
    data=${data%/}
  done
  case "$data" in
    /) parent=/ ;;
    */*)
      parent=${data%/*}
      [ -n "$parent" ] || parent=/
      ;;
    *) parent=. ;;
  esac
  printf '%s\n' "$parent"
}

# Any adapter selection or exemption derived from a home's `.tasks.toml` is only
# as safe as that file, so validate it before reading it.
fm_backlog_config_present() {  # <root> <authorized-root>
  local root=$1 authorized_root=$2 tasks_config="$1/.tasks.toml"
  if [ -e "$tasks_config" ] || [ -L "$tasks_config" ]; then
    # Leave a dangling config symlink for the backend resolver to diagnose as
    # unreadable; reject an existing special file through the home-bound
    # validator before any backend parser can touch it.
    if [ -L "$tasks_config" ] && [ ! -e "$tasks_config" ]; then
      return 0
    fi
    fm_backlog_record_present "$tasks_config" "tasks-axi config" "$authorized_root" || return 1
  fi
  return 0
}

# Every home is bound to its own data directory, whichever adapter it configures,
# so the boundary is authorized first and unconditionally. Only the markdown
# backlog's regular-file requirement is adapter-specific: another adapter keeps
# its rows in its own workspace and need not carry <data>/backlog.md at all.
fm_backlog_source_present() {  # <data-dir> <authorized-data-dir> [root authorized-root]
  local data=$1 authorized_data=$2 root=${3:-} authorized_root=${4:-} file backend
  if [ -z "$root" ]; then
    root=$(fm_backlog_root "$data") || return 1
    authorized_root=$(fm_backlog_authorized_root "$authorized_data")
  fi
  if [ -z "$authorized_root" ]; then
    authorized_root=$(fm_backlog_authorized_root "$authorized_data")
  fi
  fm_backlog_config_present "$root" "$authorized_root" || return 1
  backend=$(fm_tasks_axi_backend "$root" 2>&1) || {
    FM_BACKLOG_TRANSITION_ERROR=$backend
    return 2
  }
  file=$(fm_backlog_file "$data") || return 1
  if [ "$backend" = markdown ]; then
    fm_backlog_record_present "$file" "backlog file" "$authorized_data"
    return $?
  fi
  fm_backlog_record_parent_authorized "$file" "backlog data directory" "$authorized_data" parent-only
}

# Resolve how the owning home's backlog is addressed, for reads and mutations
# alike: sets FM_BACKLOG_AXI_ROOT to the cd target and FM_BACKLOG_AXI_FILE to
# the markdown --file path, empty for every other backend. This is the single
# place that decision is made. A markdown backlog is addressed as
# <data>/backlog.md so the change lands in the home that owns the task
# regardless of the caller's working directory; any other configured adapter
# is addressed by that root alone, because --file would override the adapter's
# own workspace path. The caller invokes fm_tasks_axi inside its own subshell
# - the bound wrapper execs, so a nested subshell here would add a process
# layer between tasks-axi and the caller, which the lock-holding callers'
# interruption contract counts on not existing.
fm_backlog_tasks_axi_addressing() {  # <data-dir>
  FM_BACKLOG_AXI_FILE=
  local data root backend
  data=$(fm_backlog_data_absolute "$1") || return $?
  root=$(fm_backlog_root "$data") || return $?
  backend=$(fm_tasks_axi_backend "$root" 2>&1) || {
    FM_BACKLOG_TRANSITION_ERROR=$backend
    return 2
  }
  FM_BACKLOG_AXI_ROOT=$root
  if [ "$backend" = markdown ]; then
    FM_BACKLOG_AXI_FILE=$(fm_backlog_file "$data") || return 1
  fi
}

fm_backlog_transition_applies() {  # <config-dir> <data-dir> <kind>
  local config=$1 data authorized_data=$2 kind=$3 file root backend authorized_root
  FM_BACKLOG_TRANSITION_SKIP=
  if [ "$kind" = secondmate ]; then
    FM_BACKLOG_TRANSITION_SKIP="secondmates are not backlog items"
    return 1
  fi
  if fm_backlog_backend_manual "$config"; then
    FM_BACKLOG_TRANSITION_SKIP="config/backlog-backend selects manual editing"
    return 1
  fi
  if ! data=$(fm_backlog_data_absolute "$2"); then
    FM_BACKLOG_TRANSITION_ERROR="data directory cannot be resolved: $2"
    return 2
  fi
  root=$(fm_backlog_root "$data") || return 2
  authorized_root=$(fm_backlog_authorized_root "$authorized_data")
  fm_backlog_config_present "$root" "$authorized_root" || return 2
  backend=$(fm_tasks_axi_backend "$root" 2>&1) || {
    FM_BACKLOG_TRANSITION_ERROR=$backend
    return 2
  }
  if [ "$backend" = markdown ]; then
    file=$(fm_backlog_file "$data") || return 2
    if [ ! -e "$file" ] && [ ! -L "$file" ]; then
      FM_BACKLOG_TRANSITION_SKIP="this home keeps no markdown backlog at $file"
      return 1
    fi
  fi
  if ! fm_backlog_source_present "$data" "$authorized_data" "$root" "$authorized_root"; then
    return 2
  fi
  if ! fm_tasks_axi_compatible; then
    FM_BACKLOG_TRANSITION_ERROR="automatic backlog transitions require tasks-axi ${FM_TASKS_AXI_MIN:-(unknown minimum)} or newer with the required update and mv features"
    return 2
  fi
  return 0
}

# Run `tasks-axi` with an optional FM_TASKS_AXI_TIMEOUT bound. A caller that
# holds a lock across the call - the spawn commit and its preservation
# read-back run under the per-task meta lock - sets the bound, so an
# unresponsive tasks-axi cannot hold that lock open indefinitely. The bound is
# fm_exec_timed's (bin/fm-timeout-lib.sh), with one further bound of grace
# before KILL so a tasks-axi that ignores SIGTERM cannot outlive it either; the
# callers treat fm_timed_out statuses as the bound expiring and report the
# timeout as the reason through their existing error plumbing. A bound that
# cannot be enforced on this host fails closed instead of running unbounded.
# Must be the last command of a subshell: the exec keeps the tasks-axi process
# exactly where the plain call sat, and the bound kills the child, not the
# caller.
fm_tasks_axi_timeout_expired() {  # <status>
  fm_timed_out "$1"
}

fm_tasks_axi() {
  local bound=${FM_TASKS_AXI_TIMEOUT:-}
  local owner_bin
  local command=(tasks-axi)
  if [ -n "${FM_WORK_MUTATION_DATA:-}" ] && { [ "${1:-}" = add ] || [ "${1:-}" = create ]; }; then
    owner_bin=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
    command=(python3 "$owner_bin/fm_delivery.py" create-task "$FM_WORK_MUTATION_DATA" -- tasks-axi)
  fi
  if [ -n "${FM_WORK_MUTATION_DATA:-}" ] && [ -e "${FM_CONFIG_OVERRIDE:-${FM_WORK_MUTATION_DATA%/*}/config}/fleet-ledger" ]; then
    owner_bin=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
    command=(python3 "$owner_bin/fm_delivery.py" ledger-mutation "$FM_WORK_MUTATION_DATA" -- "${command[@]}")
  fi
  if [ -n "${FM_WORK_MUTATION_DATA:-}" ] && { [ -e "$FM_WORK_MUTATION_DATA/.work.lock" ] || [ -L "$FM_WORK_MUTATION_DATA/.work.lock" ]; }; then
    command=(python3 "$FM_WORK_LOCK_OWNER" "$FM_WORK_MUTATION_DATA" "${command[@]}")
  elif [ -n "${owner_bin:-}" ]; then
    command=(python3 "$FM_WORK_LOCK_OWNER" "$FM_WORK_MUTATION_DATA" "${command[@]}")
  fi
  if [ -z "$bound" ]; then
    exec "${command[@]}" "$@"
  fi
  fm_exec_timed "$bound" "$bound" "${command[@]}" "$@"
}

# Print one row's `tasks-axi show` output (plus stderr) from the addressing
# fm_backlog_tasks_axi_addressing resolved, with `--file` only for the markdown
# backend. Addressing or backend-resolution errors return before tasks-axi runs;
# otherwise its exit status is preserved. Extra flags (--full) pass through.
#
# Every read is bounded, because a wedged backend read here is what blinds a
# whole session start: bin/fm-bootstrap.sh's reconcile and close-replay sweeps
# call this once per item, and one unbounded read consumes the entire
# FM_SESSION_START_TIMEOUT and truncates the digest before the wake queue,
# supervision instructions, fleet state and context sections ever print. The
# bound turns that into a loud partial reconcile: the caller reports the item it
# could not read and moves to the next one.
#
# A per-item bound alone is not enough on a home carrying a large fleet, because
# N wedged items still cost N bounds and the digest is truncated anyway. So the
# first bound hit latches FM_BACKLOG_ROW_SHOW_WEDGED and every later read in the
# same sweep returns immediately, still naming its own item so nothing is
# silently skipped. This function only READS that latch: it runs inside a
# command substitution, and a write here would die with the subshell, so the
# callers that capture its status set it. The latch is deliberately
# process-wide because these scripts are short-lived and a backend that wedged
# once will wedge again within the same run.
fm_backlog_row_show() {  # <resolved-data-dir> <id> [flag...]
  local data=$1 id=$2 out status addressing_status secs=${FM_BACKLOG_ROW_TIMEOUT_SECS:-10}
  shift 2
  # A non-positive bound is not a bound (fm-timeout-lib.sh), and a padded zero
  # such as 00 is still zero, so the digits test alone would let the very read
  # this bound exists to prevent back in. Compare arithmetically, tolerating a
  # value too large for the shell to compare at all.
  case "$secs" in ''|*[!0-9]*) secs=10 ;; esac
  [ "$secs" -gt 0 ] 2>/dev/null || secs=10
  fm_backlog_tasks_axi_addressing "$data"
  addressing_status=$?
  if [ "$addressing_status" -ne 0 ]; then
    [ -z "${FM_BACKLOG_TRANSITION_ERROR:-}" ] || printf '%s\n' "$FM_BACKLOG_TRANSITION_ERROR" >&2
    return "$addressing_status"
  fi
  if [ "$FM_BACKLOG_ROW_SHOW_WEDGED" = 1 ]; then
    printf 'tasks-axi show %s skipped: the backlog backend already exceeded its %ss read bound\n' "$id" "$secs"
    return 124
  fi
  if [ -n "$FM_BACKLOG_AXI_FILE" ]; then
    set -- "$@" --file "$FM_BACKLOG_AXI_FILE"
  fi
  # shellcheck disable=SC2016  # Expansion is deliberately deferred to the child shell.
  out=$(fm_run_timed "$secs" bash -c 'cd "$1" 2>/dev/null || exit 1; shift; exec tasks-axi show "$@"' \
    _ "$FM_BACKLOG_AXI_ROOT" "$id" "$@" 2>&1)
  status=$?
  # A backend that wrote a header or a progress line before wedging leaves that
  # fragment as the first output line, and every caller reads the first line as
  # the failure reason. Whatever a timed-out read managed to emit is incomplete
  # by definition, so the bound speaks for it instead.
  if [ "$status" -eq 124 ]; then
    printf 'tasks-axi show %s exceeded its %ss backlog read bound\n' "$id" "$secs"
  else
    printf '%s\n' "$out"
  fi
  return "$status"
}

fm_backlog_row_list() {  # <resolved-data-dir> [flag...]
  local data=$1 addressing_status
  shift
  fm_backlog_tasks_axi_addressing "$data"
  addressing_status=$?
  if [ "$addressing_status" -ne 0 ]; then
    [ -z "${FM_BACKLOG_TRANSITION_ERROR:-}" ] || printf '%s\n' "$FM_BACKLOG_TRANSITION_ERROR" >&2
    return "$addressing_status"
  fi
  if [ -n "$FM_BACKLOG_AXI_FILE" ]; then
    (cd "$FM_BACKLOG_AXI_ROOT" 2>/dev/null && fm_tasks_axi list "$@" --file "$FM_BACKLOG_AXI_FILE" 2>&1)
  else
    (cd "$FM_BACKLOG_AXI_ROOT" 2>/dev/null && fm_tasks_axi list "$@" 2>&1)
  fi
}

fm_backlog_row_probe() {  # <data-dir> <id> [--full]
  local data authorized_data=$1 id=$2 out state held blocked hold_kind command_status source_status fields end_marker
  FM_BACKLOG_ROW_SHOWN_BODY=
  FM_BACKLOG_ROW_SHOWN_ID=
  if ! data=$(fm_backlog_data_absolute "$1"); then
    FM_BACKLOG_ROW_RESULT=error
    FM_BACKLOG_ROW_STATE=
    FM_BACKLOG_ROW_ERROR="data directory cannot be resolved: $1"
    return 1
  fi
  FM_BACKLOG_ROW_RESULT=error
  FM_BACKLOG_ROW_STATE=
  FM_BACKLOG_ROW_HOLD_KIND=
  FM_BACKLOG_ROW_KIND=
  FM_BACKLOG_ROW_CREATED=
  FM_BACKLOG_ROW_ERROR=
  fm_backlog_source_present "$data" "$authorized_data"
  source_status=$?
  if [ "$source_status" -ne 0 ]; then
    FM_BACKLOG_ROW_ERROR=$FM_BACKLOG_TRANSITION_ERROR
    return "$source_status"
  fi
  out=$(fm_backlog_row_show "$data" "$id" ${3:+"$3"})
  command_status=$?
  [ "$command_status" -ne 124 ] || FM_BACKLOG_ROW_SHOW_WEDGED=1
  if [ "$command_status" -ne 0 ]; then
    if printf '%s\n' "$out" | grep -q '^code: NOT_FOUND$'; then
      FM_BACKLOG_ROW_RESULT=not_found
    else
      FM_BACKLOG_ROW_ERROR=$(printf '%s\n' "$out" | sed -n '1p')
      if [ -z "$FM_BACKLOG_ROW_ERROR" ]; then
        if fm_tasks_axi_timeout_expired "$command_status" && [ -n "${FM_TASKS_AXI_TIMEOUT:-}" ]; then
          FM_BACKLOG_ROW_ERROR="tasks-axi show $id did not finish within ${FM_TASKS_AXI_TIMEOUT}s"
        else
          FM_BACKLOG_ROW_ERROR="tasks-axi show $id failed with no output"
        fi
      fi
    fi
    return "$command_status"
  fi
  # Parse the whole answer once, including a long hold reason. Preserve
  # first-field semantics and every displayed ID so ambiguous identity
  # cannot turn into a successful exact match. Do not echo a private body
  # for callers that requested only the summary.
  fields=$(printf '%s\n' "$out" | LC_ALL=C awk -v full="${3:-}" '
    !s && sub(/^  state: */, "") { state=$0; s=1; next }
    !h && sub(/^  held: */, "") { held=$0; h=1; next }
    !b && sub(/^  blocked: */, "") { blocked=$0; b=1; next }
    !o && sub(/^  hold_kind: */, "") { hold=$0; o=1; next }
    !k && sub(/^  kind: */, "") { kind=$0; k=1; next }
    NR > 1 && !c && sub(/^  created: /, "") { created=$0; c=1; next }
    full == "--full" && sub(/^  id: /, "") { ids[++count]=$0; next }
    full == "--full" && !d && sub(/^  body: /, "") { body=$0; d=1 }
    END {
      print state; print held; print blocked; print hold; print kind; print created
      print body; print "complete"
      for (i=1; i<=count; i++) print ids[i]
    }
  ') || {
    FM_BACKLOG_ROW_ERROR="tasks-axi show $id: cannot read task fields"
    return 1
  }
  {
    IFS= read -r state
    IFS= read -r held
    IFS= read -r blocked
    IFS= read -r hold_kind
    IFS= read -r FM_BACKLOG_ROW_KIND
    IFS= read -r FM_BACKLOG_ROW_CREATED
    IFS= read -r FM_BACKLOG_ROW_SHOWN_BODY
    IFS= read -r end_marker
    IFS= read -r -d '' FM_BACKLOG_ROW_SHOWN_ID || :
  } <<< "$fields"
  FM_BACKLOG_ROW_SHOWN_ID=${FM_BACKLOG_ROW_SHOWN_ID%$'\n'}
  if [ "$end_marker" != complete ]; then
    FM_BACKLOG_ROW_ERROR="tasks-axi show $id: incomplete task fields"
    return 1
  fi
  if [ -z "$state" ]; then
    FM_BACKLOG_ROW_ERROR="tasks-axi show $id returned no state"
    return 1
  fi
  FM_BACKLOG_ROW_RESULT=found
  FM_BACKLOG_ROW_STATE="$state ${held:-no} ${blocked:-no}"
  case "$hold_kind" in
    ''|'"-"'|-) FM_BACKLOG_ROW_HOLD_KIND= ;;
    *) FM_BACKLOG_ROW_HOLD_KIND=$hold_kind ;;
  esac
  return 0
}

# Decode the single displayed body field. Older JSON::PP needs allow_nonref
# for the quoted bare string. Emit UTF-8 bytes so callers can round-trip it.
fm_backlog_decode_body() {
  LC_ALL=C perl -MJSON::PP -e '
    local $/;
    my $shown = <STDIN>;
    $shown =~ s/\s+\z//;
    exit 0 if $shown eq "" || $shown eq "-";
    my $value = $shown =~ /\A"/
      ? JSON::PP->new->utf8->allow_nonref->decode($shown) : $shown;
    binmode STDOUT, ":raw";
    utf8::encode($value) if utf8::is_utf8($value);
    print $value unless $value eq "-";
  '
}

# Section-aware extraction from a .tasks.toml: only the named keys inside the
# named section, comments stripped. Prints "<key> <value>" lines.
fm_backlog_toml_section_entries() {  # <toml-file> <section> <key-alternation>
  [ -f "$1" ] || return 0
  LC_ALL=C awk -v section="[$2]" -v keys="^($3)[[:space:]]*=" '
    function trim(v) { sub(/^[[:space:]]+/, "", v); sub(/[[:space:]]+$/, "", v); return v }
    BEGIN { insection = 0 }
    {
      line = $0
      sub(/[[:space:]]*#.*/, "", line)
      line = trim(line)
      if (line ~ /^\[[^]]+\]$/) { insection = (line == section); next }
      if (!insection) next
      if (line ~ keys) {
        key = line
        sub(/[[:space:]]*=.*/, "", key)
        sub(/^[^=]*=[[:space:]]*/, "", line)
        gsub(/^"|"$/, "", line); gsub(/^'\''|'\''$/, "", line)
        printf "%s %s\n", key, line
      }
    }
  ' "$1"
}

# The [markdown] archive key tasks-axi would honour, resolved with tasks-axi's
# own source precedence: the backlog root's .tasks.toml first, then the
# user-level $HOME/.tasks-axi/config.toml. Empty when neither sets it; a relative
# value resolves against the backlog root wherever it was configured, the way
# tasks-axi resolves it.
fm_backlog_markdown_archive_setting() {  # <backlog-root>
  local root=$1 archive
  archive=$(fm_backlog_toml_section_entries "$root/.tasks.toml" markdown archive | sed -n 's/^archive //p' | head -1)
  if [ -z "$archive" ] && [ -n "${HOME:-}" ]; then
    archive=$(fm_backlog_toml_section_entries "$HOME/.tasks-axi/config.toml" markdown archive | sed -n 's/^archive //p' | head -1)
  fi
  printf '%s\n' "$archive"
}

# The archive tasks-axi writes: the [markdown] archive key resolved against the
# backlog root, else done-archive.md beside the addressed backlog file. Returns
# 1 when the configured backend keeps no markdown archive.
fm_backlog_markdown_archive_path() {  # <data-dir>
  local data root backend
  data=$(fm_backlog_data_absolute "$1") || return 1
  root=$(fm_backlog_root "$data") || return 1
  backend=$(fm_tasks_axi_backend "$root" 2>/dev/null) || return 1
  [ "$backend" = markdown ] || return 1
  fm_backlog_markdown_archive_path_resolved "$data" "$root"
}

# Use an already resolved data directory and an already validated markdown root.
fm_backlog_markdown_archive_path_resolved() {  # <absolute-data-dir> <markdown-root>
  local data=$1 root=$2 archive
  archive=$(fm_backlog_markdown_archive_setting "$root")
  case "$archive" in
    '') archive="${data%/}/done-archive.md" ;;
    /*) ;;
    *) archive="$root/$archive" ;;
  esac
  printf '%s\n' "$archive"
}

fm_backlog_archive_rows() {  # <archive-file> <exact-id|--list> [--unique]
  local archive=$1 id=$2
  LC_ALL=C awk -v id="$id" -v unique="${3:-}" '
    /^- \[.\] / {
      rest = substr($0, 7)
      split(rest, fields, /[[:space:]]/)
      key = fields[1]
      inrow = (id == "--list" || key == id)
      if (inrow) {
        if (unique == "--unique") occurrences[key]++
        blocks[key] = $0 "\n"
      }
      next
    }
    inrow && ($0 == "" || $0 ~ /^[[:space:]]/) { blocks[key] = blocks[key] $0 "\n"; next }
    { inrow = 0 }
    END {
      if (id == "--list") { for (key in blocks) printf "%s", blocks[key] }
      else if (unique == "--unique" && occurrences[id] > 1) exit 2
      else printf "%s", blocks[id]
    }
  ' "$archive"
}

# A current row supersedes its archived history, including after reopening.
fm_backlog_task_wait_state() {  # <data-dir> <exact-id> [archive-distinct]: 0 closed, 1 open, 2 unreadable, 3 missing, 6 archived
  local data=$1 id=$2 row
  if fm_backlog_row_probe "$data" "$id"; then
    fm_backlog_wait_state_code "${FM_BACKLOG_ROW_STATE%% *}"
    return
  fi
  [ "$FM_BACKLOG_ROW_RESULT" = not_found ] || return 2
  row=$(fm_backlog_read_archive "$data" "$id") || return 2
  case "$row" in
    '- [x] '*) if [ "${3:-}" = archive-distinct ]; then return 6; fi; return 0 ;;
    '') return 3 ;;
    *) return 2 ;;
  esac
}

fm_backlog_wait_state_code() {  # <current backend state>
  case "$1" in
    done) return 0 ;;
    queued|in_flight) return 1 ;;
    *) return 2 ;;
  esac
}

# Native backlog results distinguish dependencies and future dates from
# prose holds. Use only after a successful probe of an open backlog row.
fm_backlog_open_prerequisite_code() {
  case "$FM_BACKLOG_ROW_HOLD_KIND:$FM_BACKLOG_ROW_STATE" in
    future:*' yes '*|*' yes') return 5 ;;
    captain:*|parked:*|external:*) return 4 ;;
  esac
}

fm_backlog_read_archive() {  # <data-dir> <exact-id|--list> [--unique]
  local data=$1 id=$2 archive
  archive=$(fm_backlog_markdown_archive_path "$data") || return 2
  [ ! -L "$archive" ] || return 2
  [ -e "$archive" ] || return 0
  [ -f "$archive" ] && [ -r "$archive" ] || return 2
  fm_backlog_archive_rows "$archive" "$id" "${3:-}"
}

# A manual markdown home can read its own current backlog without tasks-axi.
# Treat anything outside a checked Done row as open, including legacy rows.
fm_backlog_manual_wait_states() {  # <backlog-file>
  LC_ALL=C awk '
    /^## / { done = ($0 ~ /^## Done[[:space:]]*$/); next }
    /^- \[.\] / {
      split(substr($0, 7), fields, /[[:space:]]/)
      id = fields[1]
      if (id !~ /^[A-Za-z0-9_][A-Za-z0-9._-]*$/) next
      if (id in code || !(done && /^- \[x\] /)) code[id] = 1
      else code[id] = 0
    }
    END { for (id in code) printf "%s\t%s\n", id, code[id] }
  ' "$1"
}

# Resolve a set from one complete current listing and one retained archive
# read. An incomplete current listing cannot certify any archive-only state.
# Current rows come first and a first occurrence supersedes archived history.
# A caller that supplies its config dir can use manual markdown when selected.
fm_backlog_task_wait_states() {  # <data-dir> [config-dir]: <id> TAB <wait-state-code> TAB <close-date>
  local data=$1 config=${2:-} listing current archived id state closed result root
  fm_backlog_source_present "$data" "$data" || return 2
  if [ -n "$config" ] && fm_backlog_backend_manual "$config" &&
     root=$(fm_backlog_root "$data") &&
     [ "$(fm_tasks_axi_backend "$root")" = markdown ]; then
    fm_backlog_manual_wait_states "${data%/}/backlog.md" || return 2
  else
    listing=$(FM_TASKS_AXI_TIMEOUT=${FM_BACKLOG_ROW_TIMEOUT_SECS:-10} fm_backlog_row_list "$data" --fields closed) || return 2
    current=$(printf '%s\n' "$listing" | LC_ALL=C awk -F, '
      /^count: [0-9]+$/ { count = $0; sub(/^count: /, "", count) }
      /^tasks\[[0-9]+\]\{id,state,/ { table = 1; next }
      /^  / && table {
        id = $1
        sub(/^  /, "", id)
        gsub(/^"|"$/, "", id)
        if (id !~ /^[A-Za-z0-9_][A-Za-z0-9._-]*$/ || seen[id]++) exit 1
        print id "\t" $2 "\t" $NF
        rows++
        next
      }
      { table = 0 }
      END { if (count == "" || rows != count + 0) exit 1 }
    ') || return 2
    while IFS=$'\t' read -r id state closed; do
      [ -n "$id" ] || continue
      result=0
      fm_backlog_wait_state_code "$state" || result=$?
      printf '%s\t%s\t%s\n' "$id" "$result" "$closed"
    done <<< "$current"
  fi
  if archived=$(fm_backlog_read_archive "$data" --list); then
    printf '%s\n' "$archived" | LC_ALL=C awk '
      /^- \[x\] / {
        date = ""
        if (match($0, /\((closed|done|merged|reported) [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]\)[[:space:]]*$/))
          date = substr($0, RSTART + index(substr($0, RSTART), " "), 10)
        print $3 "\t0\t" date
      }
      /^- \[.\] / && !/^- \[x\] / { print $3 "\t2" }
      END { print "*\t3" }
    '
  fi
}

# Run one tasks-axi mutation against <home>'s backlog, capturing its first
# output line in FM_BACKLOG_TRANSITION_ERROR on failure. The home boundary is
# authorized through fm_backlog_source_present first; fm_backlog_tasks_axi owns
# how the selected adapter is addressed (ADDRESSING above).
fm_backlog_mutate() {  # <data-dir> <verb> <id> [flag...]
  local data authorized_data=$1 verb=$2 id=$3 out command_status source_status lock_owner
  if ! data=$(fm_backlog_data_absolute "$1"); then
    FM_BACKLOG_TRANSITION_ERROR="data directory cannot be resolved: $1"
    return 1
  fi
  shift 3
  FM_BACKLOG_TRANSITION_ERROR=
  fm_backlog_source_present "$data" "$authorized_data"
  source_status=$?
  [ "$source_status" -eq 0 ] || return "$source_status"
  fm_backlog_tasks_axi_addressing "$data"
  source_status=$?
  [ "$source_status" -eq 0 ] || return "$source_status"
  lock_owner="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm_work_lock.py"
  if [ -n "$FM_BACKLOG_AXI_FILE" ]; then
    out=$(cd "$FM_BACKLOG_AXI_ROOT" 2>/dev/null && FM_WORK_MUTATION_DATA="$data" FM_WORK_LOCK_OWNER="$lock_owner" fm_tasks_axi "$verb" "$id" "$@" --file "$FM_BACKLOG_AXI_FILE" 2>&1)
  else
    out=$(cd "$FM_BACKLOG_AXI_ROOT" 2>/dev/null && FM_WORK_MUTATION_DATA="$data" FM_WORK_LOCK_OWNER="$lock_owner" fm_tasks_axi "$verb" "$id" "$@" 2>&1)
  fi
  command_status=$?
  if [ "$command_status" -eq 0 ]; then
    case "$verb" in start|reopen) fm_backlog_invalidate_completion "$data" "$id" ;; esac
    return 0
  fi
  FM_BACKLOG_TRANSITION_ERROR=$(printf '%s\n' "$out" | sed -n '1p')
  if [ -z "$FM_BACKLOG_TRANSITION_ERROR" ]; then
    if fm_tasks_axi_timeout_expired "$command_status" && [ -n "${FM_TASKS_AXI_TIMEOUT:-}" ]; then
      FM_BACKLOG_TRANSITION_ERROR="tasks-axi $verb $id did not finish within ${FM_TASKS_AXI_TIMEOUT}s"
    else
      FM_BACKLOG_TRANSITION_ERROR="tasks-axi $verb $id failed with no output"
    fi
  fi
  return "$command_status"
}

fm_backlog_start() {  # <data-dir> <id>
  fm_backlog_mutate "$1" start "$2"
}

# tasks-axi takes a --pr link only as a canonical GitHub or Forgejo pull request
# and refuses anything else, so a Gerrit change or GitLab merge request URL is
# recorded on the row as a note instead. Prints the note's label for such a URL
# and fails for one tasks-axi accepts. The subshell keeps the parse from
# overwriting a caller's FM_PR_* identity.
fm_backlog_pr_note_label() {  # <url>
  ( fm_pr_url_parse "$1" || exit 1
    case "$FM_PR_PROVIDER" in
      gerrit) printf 'Gerrit change\n' ;;
      gitlab) printf 'GitLab merge request\n' ;;
      *) exit 1 ;;
    esac )
}

# Check before a close that can change backlog state, including a replay.
# An already closed row can still recover its links without a fresh close.
fm_backlog_check_close_requirements() {  # <data-dir> <id> <previous-state> <kind>
  local data=$1 id=$2
  [ "$3" != "done" ] || return 0
  case "$id" in ''|[!A-Za-z0-9_]*|*[!A-Za-z0-9_.-]*) return 0 ;; esac
  [ -f "$data/$id/brief.md" ] || [ -e "$data/$id/acceptance.json" ] || [ -L "$data/$id/acceptance.json" ] || return 0
  FM_BACKLOG_TRANSITION_ERROR=$(
    # The DoD library is linted separately and only loaded in this subshell.
    # shellcheck source=/dev/null
    . "${BASH_SOURCE[0]%/*}/fm-dod-lib.sh"
    if ! fm_brief_task_heading_present "$data/$id/brief.md" "## Captain's requirements"; then
      fm_dod_legacy_acceptance "$data/$id/acceptance.json"
      exit $?
    fi
    FM_DATA_OVERRIDE="$data" fm_dod_accept_requirements "$data/$id/brief.md" "$data/$id/acceptance.json" "$4"
  )
}

fm_backlog_done() {  # <data-dir> <id> [flag...]
  local data=$1 id=$2 arg label previous_arg='' previous_state='' previous_hold=''
  local -a done_args=()
  shift 2
  for arg in "$@"; do
    if [ "$previous_arg" = --pr ] && label=$(fm_backlog_pr_note_label "$arg"); then
      done_args[${#done_args[@]}-1]=--note
      done_args+=("$label $arg")
    else
      done_args+=("$arg")
    fi
    previous_arg=$arg
  done
  if fm_backlog_row_probe "$data" "$id"; then
    previous_state=${FM_BACKLOG_ROW_STATE%% *}
    previous_hold=$FM_BACKLOG_ROW_HOLD_KIND
  fi
  fm_backlog_check_close_requirements "$data" "$id" "$previous_state" "$FM_BACKLOG_ROW_KIND" || return 1
  fm_backlog_mutate "$data" "done" "$id" "${done_args[@]+"${done_args[@]}"}"
  local done_status=$?
  [ "$done_status" -eq 0 ] || return "$done_status"
  if [ -n "$previous_state" ] && [ "$previous_state" != 'done' ] && [ "$previous_hold" != captain ]; then
    fm_backlog_record_completion "$data" "$id" "${done_args[@]+"${done_args[@]}"}"
  fi
}

# Preserve the owner close's observed instant and any explicitly supplied result.
# Replay of an already closed row can recover its result without inventing a time.
# Optional receipt failure is visible and cannot undo an authoritative close.
# bin/fm_delivery.py owns the receipt binding and its reader validation.
fm_backlog_record_completion() {  # <data-dir> <id> [--recover-completion] [close flags...]
  local data=$1 id=$2 root dir note='' recover=''
  shift 2
  if [ "${1:-}" = --recover-completion ]; then recover=$1; shift; fi
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --note) note=${2-}; break ;;
      --note=*) note=${1#--note=}; break ;;
      --pr|--report|--keep) shift ;;
    esac
    shift
  done
  if [ -n "$recover" ] && [[ "$note" != 'Result: '?* ]]; then return 0; fi
  dir=${BASH_SOURCE[0]%/*}
  root=$(fm_backlog_root "$data") || return 0
  FM_HOME="$root" python3 "$dir/fm_delivery.py" record-completion --task "$id" --data "$data" \
    --completion-note="$note" ${recover:+"$recover"} </dev/null \
    || printf 'warning: completion evidence not recorded for %s; backlog close retained\n' "$id" >&2
}

fm_backlog_invalidate_completion() {  # <data-dir> <id>
  local root dir
  dir=${BASH_SOURCE[0]%/*}
  [ -e "$1/$2/completion.json" ] || return 0
  root=$(fm_backlog_root "$1") || return 0
  FM_HOME="$root" python3 "$dir/fm_delivery.py" invalidate-completion --task "$2" \
    || printf 'warning: previous completion time could not be invalidated for %s\n' "$2" >&2
}

fm_backlog_row_artifact_supported() {
  local id=$1 flag=${2:-} value=${3:-}
  case "$flag" in
    --pr) ! fm_backlog_pr_note_label "$value" >/dev/null ;;
    --report) [ "$value" = "data/$id/report.md" ] ;;
    *) return 1 ;;
  esac
}

# Keep a captain-held row open across the removal of the work record that
# discovered it: record the finished work's deliverable as one line at the end
# of the task body (a line already present is left alone), preserve supported
# artifacts on the row, and return it to Queued, the conventional post-cleanup
# shape for an open captain call.
# bin/fm-fleet-snapshot.sh classifies that retained hold from its structured
# fields; only bin/fm-captain-hold.sh answer resolves the call.
fm_backlog_retain() {  # <data-dir> <id> [flag...]
  local data authorized_data=$1 id=$2 out command_status previous_arg=''
  local arg deliverable='' line body new_body tmp preserved_work=0 preserved_branch remaining hold_reason preserved_label
  local -a row_args=()
  if ! data=$(fm_backlog_data_absolute "$1"); then
    FM_BACKLOG_TRANSITION_ERROR="data directory cannot be resolved: $1"
    return 1
  fi
  shift 2
  FM_BACKLOG_TRANSITION_ERROR=
  for arg in "$@"; do
    case "$previous_arg" in
      --report)
        deliverable="${deliverable:+$deliverable; }report $arg"
        if fm_backlog_row_artifact_supported "$id" --report "$arg"; then
          row_args=(--report "$arg")
        fi
        ;;
      --pr)
        if fm_backlog_row_artifact_supported "$id" --pr "$arg"; then
          deliverable="${deliverable:+$deliverable; }PR $arg"
          row_args=(--pr "$arg")
        else
          deliverable="${deliverable:+$deliverable; }$(fm_backlog_pr_note_label "$arg") $arg"
        fi
        ;;
      --note)
        deliverable="${deliverable:+$deliverable; }$arg"
        case "$arg" in preserved-branch:*|preserved-path:*) preserved_work=1 ;; esac
        ;;
    esac
    previous_arg=$arg
  done
  if [ -n "$deliverable" ]; then
    out=$(fm_backlog_row_show "$data" "$id" --full)
    command_status=$?
    [ "$command_status" -ne 124 ] || FM_BACKLOG_ROW_SHOW_WEDGED=1
    if [ "$command_status" -ne 0 ]; then
      FM_BACKLOG_TRANSITION_ERROR=$(printf '%s\n' "$out" | sed -n '1p')
      [ -n "$FM_BACKLOG_TRANSITION_ERROR" ] \
        || FM_BACKLOG_TRANSITION_ERROR="tasks-axi show $id failed with no output"
      return "$command_status"
    fi
    body=$(printf '%s\n' "$out" | sed -n 's/^  body: //p' | head -1 \
      | fm_backlog_decode_body) || {
      FM_BACKLOG_TRANSITION_ERROR="could not decode the task body of $id"
      return 1
    }
    case "$deliverable" in
      preserved-branch:*|preserved-path:*) line="Preserved work: $deliverable" ;;
      *) line="Deliverable of the finished work: $deliverable" ;;
    esac
    case $'\n'"$body"$'\n' in
      *$'\n'"$line"$'\n'*) ;;
      *)
        new_body=$line
        [ -z "$body" ] || new_body=$(printf '%s\n\n%s' "$body" "$line")
        tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-backlog-retain-body.XXXXXX") || {
          FM_BACKLOG_TRANSITION_ERROR="cannot stage the deliverable for $id"
          return 1
        }
        if ! printf '%s\n' "$new_body" > "$tmp"; then
          rm -f -- "$tmp"
          FM_BACKLOG_TRANSITION_ERROR="cannot stage the deliverable for $id"
          return 1
        fi
        if ! fm_backlog_mutate "$authorized_data" update "$id" --body-file "$tmp"; then
          rm -f -- "$tmp"
          return 1
        fi
        rm -f -- "$tmp"
        ;;
    esac
  fi
  if [ "${#row_args[@]}" -gt 0 ]; then
    fm_backlog_mutate "$authorized_data" update "$id" "${row_args[@]}" || return 1
  fi
  if [ "$preserved_work" = 1 ]; then
    fm_backlog_row_probe "$data" "$id" || return 1
    case "$FM_BACKLOG_ROW_HOLD_KIND" in
      ''|external)
        preserved_label=branch
        case "$deliverable" in preserved-path:*) preserved_label=path ;; esac
        preserved_branch=${deliverable#preserved-branch:}
        preserved_branch=${preserved_branch#preserved-path:}
        case "$preserved_branch" in
          *'; remaining:'*)
            remaining=${preserved_branch#*; remaining: }
            preserved_branch=${preserved_branch%%; remaining:*}
            hold_reason="Preserved $preserved_label $preserved_branch; remaining: $remaining"
            ;;
          *) hold_reason="Preserved $preserved_label $preserved_branch requires continued work" ;;
        esac
        hold_reason=${hold_reason//(/\[}
        hold_reason=${hold_reason//)/\]}
        fm_backlog_mutate "$authorized_data" hold "$id" --kind external \
          --reason "$hold_reason" || return 1
        ;;
    esac
  fi
  fm_backlog_mutate "$authorized_data" reopen "$id"
}

fm_backlog_canonical_existing() {
  LC_ALL=C perl -MCwd=realpath -e '
    my $resolved = realpath($ARGV[0]);
    exit 1 unless defined $resolved;
    print $resolved;
  ' "$1" 2>/dev/null
}

# One resolver process checks every boundary of one record. A sweep checks a
# record per task, and starting perl for each of the four paths cost seconds
# of every session start on a loaded host. Every path is still resolved
# fresh on each call, so a boundary swapped between two checks is still seen.
fm_backlog_record_parent_authorized() {  # <path> <label> <root> [parent-only]
  local path=$1 label=$2 root=$3 parent_only=${4:-} parent base home='' error
  parent=${path%/*}
  [ "$parent" != "$path" ] || parent=.
  base=${path##*/}
  if [ -n "${FM_HOME:-}" ]; then
    case "$root" in
      "$FM_HOME"|"$FM_HOME"/*) home=$FM_HOME ;;
    esac
  fi
  error=$(LC_ALL=C perl -MCwd=realpath -e '
    my ($path, $label, $root, $home, $parent, $base, $parent_only) = @ARGV;
    sub refuse { print $_[0]; exit 1 }
    my $root_resolved = realpath($root);
    refuse("$label authorized directory cannot be resolved at $root") unless defined $root_resolved;
    refuse("$label authorized directory is not a directory at $root") unless -d $root_resolved;
    if ($home ne "") {
      my $home_resolved = realpath($home);
      refuse("$label home directory cannot be resolved at $home") unless defined $home_resolved;
      refuse("$label authorized directory resolves outside this home at $root")
        unless $root_resolved eq $home_resolved || index($root_resolved, "$home_resolved/") == 0;
    }
    my $parent_resolved = realpath($parent);
    refuse("$label parent directory cannot be resolved at $path") unless defined $parent_resolved;
    (my $expected = $parent_resolved) =~ s{/\z}{};
    $expected .= "/$base";
    my ($path_resolved, $final_matches) = ($expected, 1);
    if ($parent_only eq "" && (-e $path || -l $path)) {
      $path_resolved = realpath($path);
      refuse("$label cannot be resolved at $path") unless defined $path_resolved;
      $final_matches = $path_resolved eq $expected;
    }
    (my $root_prefix = $root_resolved) =~ s{/\z}{};
    refuse("$label resolves outside its authorized directory at $path")
      unless index($path_resolved, "$root_prefix/") == 0;
    refuse("$label resolves through a different final path at $path") unless $final_matches;
  ' "$path" "$label" "$root" "$home" "$parent" "$base" "$parent_only" 2>/dev/null) && return 0
  FM_BACKLOG_TRANSITION_ERROR=${error:-"$label boundary cannot be checked at $path"}
  return 1
}

fm_backlog_record_present() {
  local path=$1 label=${2:-record} root=$3
  fm_backlog_record_parent_authorized "$path" "$label" "$root" || return 1
  if [ ! -f "$path" ]; then
    FM_BACKLOG_TRANSITION_ERROR="$label is not a regular file at $path"
    return 1
  fi
  return 0
}

fm_backlog_record_remove() {
  local path=$1 label=$2 root=$3
  fm_backlog_record_parent_authorized "$path" "$label" "$root" || return 1
  if [ -e "$path" ] || [ -L "$path" ]; then
    fm_backlog_record_present "$path" "$label" "$root" || return 1
  fi
  if ! rm -f "$path" 2>/dev/null || [ -e "$path" ] || [ -L "$path" ]; then
    FM_BACKLOG_TRANSITION_ERROR="$label could not be removed at $path"
    return 1
  fi
  return 0
}

fm_backlog_record_publish() {
  local source=$1 target=$2 label=$3 root=$4
  fm_backlog_record_present "$source" "$label staged record" "$root" || return 1
  fm_backlog_record_parent_authorized "$target" "$label target" "$root" || return 1
  if [ -e "$target" ] || [ -L "$target" ]; then
    fm_backlog_record_present "$target" "$label target" "$root" || return 1
  fi
  if ! mv -f "$source" "$target" 2>/dev/null || ! fm_backlog_record_present "$target" "$label" "$root"; then
    [ -n "$FM_BACKLOG_TRANSITION_ERROR" ] \
      || FM_BACKLOG_TRANSITION_ERROR="$label publication failed at $target"
    return 1
  fi
  return 0
}

# Count a record's spawn generation fields and keep the last value in one
# builtin read: a field is a line whose text before its first = is exactly
# spawn_gen, and a bare spawn_gen line is a field whose value is its name.
_fm_backlog_meta_spawn_gen_read() {  # <meta>; sets _FM_SPAWN_GEN_COUNT and _FM_SPAWN_GEN_VALUE
  local line
  _FM_SPAWN_GEN_COUNT=0 _FM_SPAWN_GEN_VALUE=
  [ -r "$1" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      spawn_gen) _FM_SPAWN_GEN_COUNT=$((_FM_SPAWN_GEN_COUNT + 1)); _FM_SPAWN_GEN_VALUE=$line ;;
      spawn_gen=*) _FM_SPAWN_GEN_COUNT=$((_FM_SPAWN_GEN_COUNT + 1)); _FM_SPAWN_GEN_VALUE=${line#*=} ;;
    esac
  done < "$1" 2>/dev/null || return 1
}

# Accept the generation just read, which must be exactly one valid field.
_fm_backlog_meta_spawn_gen_accept() {  # <meta>
  local meta=$1 count=$_FM_SPAWN_GEN_COUNT value=$_FM_SPAWN_GEN_VALUE
  if [ "$count" -ne 1 ]; then
    FM_BACKLOG_TRANSITION_ERROR="task record $meta has $count spawn generation fields; exactly one is required"
    return 1
  fi
  case "$value" in
    ''|.*|*[!A-Za-z0-9._-]*)
      FM_BACKLOG_TRANSITION_ERROR="invalid spawn generation in task record $meta"
      return 1
      ;;
  esac
  FM_BACKLOG_META_SPAWN_GEN=$value
}

fm_backlog_meta_spawn_gen() {
  local meta=$1 state=$2
  FM_BACKLOG_META_SPAWN_GEN=
  fm_backlog_record_present "$meta" "task record" "$state" || return 1
  _fm_backlog_meta_spawn_gen_read "$meta" || {
    FM_BACKLOG_TRANSITION_ERROR="unreadable spawn generation in task record $meta"
    return 1
  }
  _fm_backlog_meta_spawn_gen_accept "$meta"
}

# The same incarnation, read for a caller that only needs to notice a CHANGE.
# A record predating the field carries no incarnation to compare, so it yields
# an empty value and proceeds instead of refusing; comparing that empty value
# across a wait still catches a record that gained, lost, or altered one. An
# ambiguous or unreadable field is still an error, because a record that cannot
# name one exact incarnation cannot be compared at all.
fm_backlog_meta_spawn_gen_optional() {  # <meta> <state>
  local meta=$1 state=$2
  FM_BACKLOG_META_SPAWN_GEN=
  fm_backlog_record_present "$meta" "task record" "$state" || return 1
  _fm_backlog_meta_spawn_gen_read "$meta" || {
    FM_BACKLOG_TRANSITION_ERROR="unreadable spawn generation in task record $meta"
    return 1
  }
  [ "$_FM_SPAWN_GEN_COUNT" -ne 0 ] || return 0
  _fm_backlog_meta_spawn_gen_accept "$meta"
}

fm_backlog_row_already_started() {  # <row-state> <relaunch: 0|1> <hold-kind>
  # An external hold may be waiting for the existing worker's own work.
  # Replacing that worker leaves the In-flight row and its hold intact.
  case "$1:$2:$3" in
    "in_flight no no:"*|"in_flight yes no:1:external") return 0 ;;
    *) return 1 ;;
  esac
}

fm_backlog_row_dispatchable() {  # <row-state> <relaunch: 0|1> <hold-kind>
  [ "$1" = "queued no no" ] || fm_backlog_row_already_started "$@"
}

# Read-only dispatch eligibility shared by a fresh launch and a relaunch.
# Sets BACKLOG_TRANSITION and BACKLOG_ROW_STATE for the launch owner.
fm_backlog_has_dispatch_plan() {  # <data> <id>
  grep -Eq '^# Implementation dispatch[[:space:]]*$' "$1/$2/brief.md"
}

fm_backlog_dispatch_check_work() {  # <config> <data> <state> <id> <relaunch>
  local config=$1 data=$2 state=$3 id=$4 gate age code marked=0 noticed=0
  FM_BACKLOG_DISPATCH_PLAN=
  FM_BACKLOG_DISPATCH_DOCUMENTS=
  if fm_backlog_has_dispatch_plan "$data" "$id"; then marked=1; fi
  local args=(work dispatch-check --task "$id")
  if [ "${FM_BACKLOG_CAPTURE_REVIEW:-0}" = 1 ]; then
    args+=(--review-documents)
  fi
  [ "$5" -ne 1 ] || args+=(--relaunch)
  [ -z "${FM_WORK_DISPATCH_ORDER:-}" ] || args+=(--order-revision "$FM_WORK_DISPATCH_ORDER")
  if [ "$marked" = 0 ] && [ -z "${FM_WORK_DISPATCH_ORDER:-}" ] && [ ! -e "$data/work-structure.json" ] &&
    [ ! -L "$data/work-structure.json" ]; then
    # An upgraded home may have old rows and no work overlay yet.
    age=$(python3 -B "$SCRIPT_DIR/fm_work_alignment.py" "$data" "$id" "$FM_BACKLOG_ROW_CREATED") || return 1
    [ "$age" = review ] || return 0
  fi
  # A lifecycle handoff has no queued dispatch to replay if its old agent
  # has stopped. Repeat only the owner's read-only contention verdict.
  while ! gate=$(FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$data" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$config" \
    bash "$SCRIPT_DIR/fm-tasks-axi.sh" "${args[@]}"); do
    code=$(jq -r 'select(.state == "rejected") | .code // empty' <<< "$gate" 2>/dev/null) || code=
    if [ "$code" = busy ] && [ "${FM_BACKLOG_WAIT_ON_WORK_BUSY:-0}" = 1 ]; then
      FM_BACKLOG_WORK_BUSY_WAITED=1
      if [ "$noticed" = 0 ]; then
        printf 'dispatch: work controls are busy; waiting to check %s\n' "$id" >&2
        noticed=1
      fi
      sleep 2
      continue
    fi
    [ -z "$gate" ] || printf '%s\n' "$gate" >&2
    case "$code" in
      dispatch_order_changed) FM_BACKLOG_DISPATCH_FACT=work-order-changed; return 78 ;;
      busy) [ "${FM_AUTODISPATCH:-0}" != 1 ] || return 78 ;;
    esac
    case "$(jq -r '.dispatch_wait // empty' <<< "$gate" 2>/dev/null)" in
      dependency)
        FM_BACKLOG_DISPATCH_WAIT=dependency
        FM_BACKLOG_DISPATCH_FACT=$(jq -cr '.dependencies | sort | join(", ")' <<< "$gate") || return 1 ;;
      permission)
        FM_BACKLOG_DISPATCH_WAIT=permission
        FM_BACKLOG_DISPATCH_FACT=$(jq -r 'if .code == "plan_alignment" then "work-plan-alignment" else "work-hierarchy-pause" end' <<< "$gate") || return 1 ;;
    esac
    echo "error: work controls prevent dispatch of $id" >&2
    return 1
  done
  FM_BACKLOG_DISPATCH_PLAN=$(jq -c '.implementation_plan | objects' <<< "$gate") || return 1
  if [ "$marked" = 1 ] && [ -z "$FM_BACKLOG_DISPATCH_PLAN" ]; then
    echo "error: the native review dependency for $id could not be verified" >&2
    return 1
  fi
  if [ -n "$FM_BACKLOG_DISPATCH_PLAN" ] && [ "${FM_BACKLOG_CAPTURE_REVIEW:-0}" = 1 ]; then
    FM_BACKLOG_DISPATCH_DOCUMENTS=$(jq -ce '.implementation_documents | objects' <<< "$gate") || return 1
    gate=$(jq -c 'del(.implementation_documents)' <<< "$gate") || return 1
  fi
  [ -z "$gate" ] || printf '%s\n' "$gate" >&2
}

fm_backlog_dispatch_preflight() { # <config> <data> <state> <kind> <id> [relaunch] [--full]
  local config=$1 data=$2 state=$3 kind=$4 id=$5 relaunch=${6:-0} rc
  BACKLOG_TRANSITION=0
  BACKLOG_ROW_STATE=
  FM_BACKLOG_ROW_SHOWN_BODY=
  FM_BACKLOG_DISPATCH_PLAN=
  FM_BACKLOG_DISPATCH_DOCUMENTS=
  FM_BACKLOG_DISPATCH_WAIT=internal
  FM_BACKLOG_DISPATCH_FACT=eligibility-reader
  if fm_backlog_transition_applies "$config" "$data" "$kind"; then
    BACKLOG_TRANSITION=1
    if fm_backlog_row_probe "$data" "$id" ${7:+"$7"}; then
      BACKLOG_ROW_STATE=$FM_BACKLOG_ROW_STATE
    elif [ "$FM_BACKLOG_ROW_RESULT" = not_found ]; then
      echo "error: task $id has no backlog item in this home, so dispatching it would leave a worker no record owns; add it first (bin/fm-tasks-axi.sh add $id '<title>' --kind $kind) and re-run" >&2
      return 1
    else
      echo "error: task $id's backlog item could not be read before dispatch ($FM_BACKLOG_ROW_ERROR)" >&2
      return 1
    fi
    if ! fm_backlog_row_dispatchable "$BACKLOG_ROW_STATE" "$relaunch" "$FM_BACKLOG_ROW_HOLD_KIND"; then
      case "$BACKLOG_ROW_STATE" in
        *' yes') FM_BACKLOG_DISPATCH_WAIT=dependency; FM_BACKLOG_DISPATCH_FACT=backlog-prerequisite ;;
        *' yes no') FM_BACKLOG_DISPATCH_WAIT=permission; FM_BACKLOG_DISPATCH_FACT=backlog-hold ;;
      esac
      echo "error: this home's backlog item $id is not dispatchable in state $BACKLOG_ROW_STATE; refusing before creating its endpoint or local copy" >&2
      return 1
    fi
    fm_backlog_dispatch_check_work "$config" "$data" "$state" "$id" "$relaunch" || return "$?"
  else
    rc=$?
    if [ "$rc" -eq 2 ]; then
      echo "error: task $id cannot be dispatched because its backlog data directory is inaccessible: $data ($FM_BACKLOG_TRANSITION_ERROR)" >&2
      return 1
    fi
    if [ "$kind" = ship ] && fm_backlog_has_dispatch_plan "$data" "$id"; then
      echo "error: $id requires its native plan review dependency before dispatch ($FM_BACKLOG_TRANSITION_SKIP)" >&2
      return 1
    fi
  fi
}

fm_backlog_dispatch_transition() {  # <meta> <data> <id> <state> [relaunch: 0|1]
  local meta=$1 data=$2 id=$3 state=$4 relaunch=${5:-0} row_status
  fm_backlog_record_present "$meta" "task record" "$state" || return 1
  fm_backlog_row_probe "$data" "$id"
  row_status=$?
  if [ "$row_status" -ne 0 ]; then
    if [ "$FM_BACKLOG_ROW_RESULT" = not_found ]; then
      FM_BACKLOG_TRANSITION_ERROR="backlog item $id vanished before dispatch commit"
    else
      FM_BACKLOG_TRANSITION_ERROR=$FM_BACKLOG_ROW_ERROR
    fi
    return "$row_status"
  fi
  if fm_backlog_row_already_started "$FM_BACKLOG_ROW_STATE" "$relaunch" "$FM_BACKLOG_ROW_HOLD_KIND"; then
    return 0
  fi
  if [ "$FM_BACKLOG_ROW_STATE" = "queued no no" ]; then
    fm_backlog_start "$data" "$id"
    return $?
  fi
  FM_BACKLOG_TRANSITION_ERROR="backlog item $id is not dispatchable in state $FM_BACKLOG_ROW_STATE"
  return 1
}

fm_backlog_dispatch_rollback() {
  local meta=$1 busy_script=$2 state=$3 id=$4 gen=$5 failed=0
  fm_backlog_record_remove "$meta" "provisional task record" "$state" || failed=1
  if [ -n "$gen" ]; then
    "$busy_script" retire "$state" "$id" --gen "$gen" >/dev/null 2>&1 || failed=1
    if [ -e "$state/$id.busy-state" ] || [ -L "$state/$id.busy-state" ] \
       || [ -e "$state/$id.busy-gen" ] || [ -L "$state/$id.busy-gen" ]; then
      failed=1
    fi
  fi
  if [ "$failed" -ne 0 ]; then
    FM_BACKLOG_TRANSITION_ERROR="failed-dispatch cleanup did not remove both task and busy records for $id"
    return 1
  fi
  return 0
}

fm_backlog_apply_close() {  # <close|retain> <data-dir> <id> [flag...]
  local mode=$1
  shift
  case "$mode" in
    close) fm_backlog_done "$@" ;;
    retain) fm_backlog_retain "$@" ;;
    *) FM_BACKLOG_TRANSITION_ERROR="unknown backlog close mode $mode"; return 2 ;;
  esac
}

fm_backlog_atomic_transition() {
  local operation=$1
  shift
  case "$operation" in
    publish) fm_backlog_record_publish "$@" ;;
    remove) fm_backlog_record_remove "$@" ;;
    dispatch) fm_backlog_dispatch_transition "$@" ;;
    rollback) fm_backlog_dispatch_rollback "$@" ;;
    *) FM_BACKLOG_TRANSITION_ERROR="unknown backlog atomic transition $operation"; return 2 ;;
  esac
}

fm_backlog_close_marker_path() {  # <state-dir> <id>
  printf '%s/%s.backlog-close\n' "$1" "$2"
}

fm_backlog_close_marker_validate() {  # <marker-path> <authorized-data-dir> <expected-id> <state-dir>
  local marker=$1 authorized_data data_resolved expected_id=$3 state=$4
  local id='' data='' marker_spawn_gen='' cleanup_incomplete=0 mode=close line raw_bytes arg_value note_branch
  local url_tail url_authority url_path url_host url_port host_rest host_label host_valid
  local percent_tail percent_valid
  local id_count=0 data_count=0 spawn_gen_count=0 cleanup_incomplete_count=0 mode_count=0
  local args=()
  FM_BACKLOG_CLOSE_VALIDATED_ID=
  FM_BACKLOG_CLOSE_VALIDATED_DATA=
  FM_BACKLOG_CLOSE_VALIDATED_SPAWN_GEN=
  FM_BACKLOG_CLOSE_VALIDATED_CLEANUP_INCOMPLETE=0
  FM_BACKLOG_CLOSE_VALIDATED_MODE=close
  FM_BACKLOG_CLOSE_VALIDATED_ARGS=()
  fm_backlog_record_present "$marker" "pending-close record" "$state" || return 1
  raw_bytes=$(fm_backlog_bytes_of_file "$marker" 2>/dev/null) || {
    FM_BACKLOG_TRANSITION_ERROR="unreadable pending-close record $marker"
    return 1
  }
  if ! fm_backlog_control_bytes_valid 1 "$raw_bytes"; then
    FM_BACKLOG_TRANSITION_ERROR="invalid control byte in pending-close record $marker"
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      id=*) id=${line#id=}; id_count=$((id_count + 1)) ;;
      data=*) data=${line#data=}; data_count=$((data_count + 1)) ;;
      spawn_gen=*) marker_spawn_gen=${line#spawn_gen=}; spawn_gen_count=$((spawn_gen_count + 1)) ;;
      cleanup_incomplete=*) cleanup_incomplete=${line#cleanup_incomplete=}; cleanup_incomplete_count=$((cleanup_incomplete_count + 1)) ;;
      mode=*) mode=${line#mode=}; mode_count=$((mode_count + 1)) ;;
      arg=*) args+=("${line#arg=}") ;;
      *) FM_BACKLOG_TRANSITION_ERROR="unreadable pending-close record $marker"; return 1 ;;
    esac
  done < "$marker"
  if [ "$mode_count" -gt 1 ]; then
    FM_BACKLOG_TRANSITION_ERROR="unreadable pending-close record $marker"
    return 1
  fi
  case "$mode" in
    close|retain) ;;
    *)
      FM_BACKLOG_TRANSITION_ERROR="invalid transition mode in pending-close record $marker"
      return 1
      ;;
  esac
  case "$id" in
    ''|.*|*[!A-Za-z0-9._-]*)
      FM_BACKLOG_TRANSITION_ERROR="invalid task identity in pending-close record $marker"
      return 1
      ;;
  esac
  if [ "$id_count" -ne 1 ] || [ "$id" != "$expected_id" ] \
     || [ "$data_count" -ne 1 ] || [ -z "$data" ] \
     || [ "$spawn_gen_count" -ne 1 ]; then
    FM_BACKLOG_TRANSITION_ERROR="unreadable pending-close record $marker"
    return 1
  fi
  case "$marker_spawn_gen" in
    ''|.*|*[!A-Za-z0-9._-]*)
      FM_BACKLOG_TRANSITION_ERROR="invalid spawn generation in pending-close record $marker"
      return 1
      ;;
  esac
  if [ "$cleanup_incomplete_count" -gt 1 ]; then
    FM_BACKLOG_TRANSITION_ERROR="unreadable pending-close record $marker"
    return 1
  fi
  case "$cleanup_incomplete" in
    0|1) ;;
    *)
      FM_BACKLOG_TRANSITION_ERROR="invalid cleanup state in pending-close record $marker"
      return 1
      ;;
  esac
  case "$data" in
    /*) ;;
    *) FM_BACKLOG_TRANSITION_ERROR="invalid data directory in pending-close record $marker"; return 1 ;;
  esac
  case "$data" in
    */../*|*/..)
      FM_BACKLOG_TRANSITION_ERROR="invalid data directory in pending-close record $marker"
      return 1
      ;;
  esac
  authorized_data=$(fm_backlog_data_absolute "$2") || {
    FM_BACKLOG_TRANSITION_ERROR="authorized data directory cannot be resolved: $2"
    return 1
  }
  data_resolved=$(fm_backlog_data_absolute "$data") || {
    FM_BACKLOG_TRANSITION_ERROR="data directory in pending-close record cannot be resolved: $data"
    return 1
  }
  if [ "$data_resolved" != "$authorized_data" ]; then
    FM_BACKLOG_TRANSITION_ERROR="foreign data directory in pending-close record $marker"
    return 1
  fi
  case "${#args[@]}" in
    0) ;;
    2)
      case "${args[0]}" in
        --note)
          # A short result is body text on a closed or captain-held row.
          [ "${args[1]}" = "local%20main" ] || {
            [[ "${args[1]}" == 'Result: '?* ]]
          } || {
            [ "$mode" = retain ] && case "${args[1]}" in
              preserved-path:*)
                note_branch=${args[1]#preserved-path:}
                case "$note_branch" in *'; remaining:'*) note_branch=${note_branch%%; remaining:*} ;; esac
                [ "$note_branch" = "$data/$id/work" ]
                ;;
              preserved-branch:*)
                note_branch=${args[1]#preserved-branch:}
                case "$note_branch" in *'; remaining:'*) note_branch=${note_branch%%; remaining:*} ;; esac
                git check-ref-format "refs/heads/$note_branch"
                ;;
              *) false ;;
            esac
          }
          ;;
        --pr)
          arg_value=${args[1]}
          [ "${#arg_value}" -le 2048 ] \
            && case "$arg_value" in https://*) true ;; *) false ;; esac \
            && case "$arg_value" in
              *[[:space:]]*|*[!A-Za-z0-9:/?\&=._#%+~@-]*) false ;;
              *) true ;;
            esac \
            && {
              url_tail=${arg_value#https://}
              url_authority=${url_tail%%/*}
              url_path=${url_tail#*/}
              url_host=$url_authority
              url_port=
              case "$url_authority" in
                *:*) url_host=${url_authority%%:*}; url_port=${url_authority#*:} ;;
              esac
              [ "$url_path" != "$url_tail" ] \
                && case "$url_host" in
                  ''|[-.]*|*[-.]|*..*|*[!A-Za-z0-9.-]*) false ;;
                  *[A-Za-z0-9]*) true ;;
                  *) false ;;
                esac \
                && {
                  host_rest=$url_host
                  host_valid=1
                  while :; do
                    host_label=${host_rest%%.*}
                    case "$host_label" in ''|-*|*-) host_valid=0; break ;; esac
                    [ "$host_rest" = "$host_label" ] && break
                    host_rest=${host_rest#*.}
                  done
                  [ "$host_valid" = 1 ]
                } \
                && case "$url_authority" in
                  *:*) case "$url_port" in ''|*[!0-9]*|??????*) false ;; *) true ;; esac ;;
                  *) true ;;
                esac \
                && case "$url_path" in *[A-Za-z0-9]*) true ;; *) false ;; esac \
                && {
                  percent_tail=$url_path
                  percent_valid=1
                  while case "$percent_tail" in *%*) true ;; *) false ;; esac; do
                    percent_tail=${percent_tail#*%}
                    case "$percent_tail" in
                      [0-9A-Fa-f][0-9A-Fa-f]*) percent_tail=${percent_tail#??} ;;
                      *) percent_valid=0; break ;;
                    esac
                  done
                  [ "$percent_valid" = 1 ]
                }
            }
          ;;
        --report)
          arg_value=${args[1]}
          [ "${#arg_value}" -le 4096 ] \
            && [ -n "${arg_value// /}" ] \
            && case "$arg_value" in .|..|-*|/*|../*|*/../*|*/..) false ;; *) true ;; esac
          ;;
        *) false ;;
      esac || { FM_BACKLOG_TRANSITION_ERROR="invalid pending-close arguments in $marker"; return 1; }
      ;;
    *) FM_BACKLOG_TRANSITION_ERROR="invalid pending-close arguments in $marker"; return 1 ;;
  esac
  FM_BACKLOG_CLOSE_VALIDATED_ID=$id
  FM_BACKLOG_CLOSE_VALIDATED_DATA=$data_resolved
  FM_BACKLOG_CLOSE_VALIDATED_SPAWN_GEN=$marker_spawn_gen
  FM_BACKLOG_CLOSE_VALIDATED_CLEANUP_INCOMPLETE=$cleanup_incomplete
  FM_BACKLOG_CLOSE_VALIDATED_MODE=$mode
  FM_BACKLOG_CLOSE_VALIDATED_ARGS=("${args[@]+"${args[@]}"}")
}

# A leading `--retain` flag records the captain-held transition (`mode=retain`)
# instead of a close; the remaining flags are the same completion links either
# transition records.
fm_backlog_close_marker_stage() {  # <temporary-path> <id> <data-dir> <spawn-gen> <state-dir> <cleanup-incomplete: 0|1> [--retain] [flag...]
  local tmp=$1 id=$2 data spawn_gen=$4 state=$5 cleanup_incomplete=$6 arg previous_arg=''
  local mode=close serialized_args=()
  data=$(fm_backlog_data_absolute "$3") || {
    FM_BACKLOG_TRANSITION_ERROR="data directory cannot be resolved: $3"
    return 1
  }
  fm_backlog_record_parent_authorized "$tmp" "pending-close staging path" "$state" || return 1
  if [ -e "$tmp" ] || [ -L "$tmp" ]; then
    FM_BACKLOG_TRANSITION_ERROR="unsafe pending-close staging path $tmp"
    return 1
  fi
  case "$cleanup_incomplete" in
    0|1) ;;
    *) FM_BACKLOG_TRANSITION_ERROR="invalid pending-close cleanup state"; return 1 ;;
  esac
  shift 6
  if [ "${1:-}" = --retain ]; then
    mode=retain
    shift
  fi
  for arg in "$@"; do
    if [ "$previous_arg" = --note ] && [ "$arg" = "local main" ]; then
      serialized_args+=("local%20main")
    else
      serialized_args+=("$arg")
    fi
    previous_arg=$arg
  done
  {
    printf 'id=%s\n' "$id"
    printf 'data=%s\n' "$data"
    printf 'spawn_gen=%s\n' "$spawn_gen"
    printf 'cleanup_incomplete=%s\n' "$cleanup_incomplete"
    [ "$mode" = close ] || printf 'mode=%s\n' "$mode"
    for arg in "${serialized_args[@]+"${serialized_args[@]}"}"; do
      printf 'arg=%s\n' "$arg"
    done
  } > "$tmp" || { rm -f "$tmp"; return 1; }
  fm_backlog_close_marker_validate "$tmp" "$data" "$id" "$state" \
    || { rm -f "$tmp"; return 1; }
}

# Record the exact close a teardown is about to perform.
fm_backlog_close_marker_write() {  # <state-dir> <id> <data-dir> <spawn-gen> [flag...]
  local state=$1 id=$2 data=$3 spawn_gen=$4 marker tmp
  fm_backlog_directory_present "$state" "state directory" || return 1
  shift 4
  marker=$(fm_backlog_close_marker_path "$state" "$id") || return 1
  tmp="$state/.$id.backlog-close.${BASHPID:-$$}"
  fm_backlog_close_marker_stage "$tmp" "$id" "$data" "$spawn_gen" "$state" 0 "$@" || return 1
  fm_backlog_atomic_transition publish "$tmp" "$marker" "pending-close record" "$state" \
    || { rm -f "$tmp"; return 1; }
}

fm_backlog_close_marker_mark_cleanup_incomplete() {  # <state-dir> <marker-path> <id> <data-dir> <spawn-gen> [flag...]
  local state=$1 marker=$2 id=$3 data=$4 spawn_gen=$5 tmp
  shift 5
  tmp="$state/.$id.backlog-close.${BASHPID:-$$}"
  fm_backlog_close_marker_stage "$tmp" "$id" "$data" "$spawn_gen" "$state" 1 "$@" || return 1
  fm_backlog_atomic_transition publish "$tmp" "$marker" "pending-close record" "$state" \
    || { rm -f "$tmp"; return 1; }
}

fm_backlog_close_marker_remove() {  # <marker-path> <state-dir>
  fm_backlog_atomic_transition remove "$1" "pending-close record" "$2"
}

fm_backlog_close_marker_clear() {  # <state-dir> <id>
  local marker
  marker=$(fm_backlog_close_marker_path "$1" "$2") || return 1
  fm_backlog_close_marker_remove "$marker" "$1"
}

# Replay one recorded close or retention. Returns 0 when the row is closed (or
# retained), the marker is stale, or an answer already closed a retained row,
# and 1 when marker validation or recovery fails. Validation completes before
# any meta or backlog mutation.
fm_backlog_close_marker_replay() {  # <state-dir> <marker-path> <authorized-data-dir>
  local state=$1 marker=$2 marker_name expected_id
  local id data marker_spawn_gen meta meta_spawn_gen row_state cleanup_incomplete mode result
  local args=() mode_flags=()
  FM_BACKLOG_CLOSE_REPLAY_RESULT=noop
  fm_backlog_directory_present "$state" "state directory" || return 1
  [ -e "$marker" ] || [ -L "$marker" ] || return 0
  marker_name=${marker##*/}
  case "$marker_name" in
    *.backlog-close) expected_id=${marker_name%.backlog-close} ;;
    *) FM_BACKLOG_TRANSITION_ERROR="invalid pending-close record name $marker"; return 1 ;;
  esac
  fm_backlog_close_marker_validate "$marker" "$3" "$expected_id" "$state" || return 1
  id=$FM_BACKLOG_CLOSE_VALIDATED_ID
  data=$FM_BACKLOG_CLOSE_VALIDATED_DATA
  marker_spawn_gen=$FM_BACKLOG_CLOSE_VALIDATED_SPAWN_GEN
  cleanup_incomplete=$FM_BACKLOG_CLOSE_VALIDATED_CLEANUP_INCOMPLETE
  mode=$FM_BACKLOG_CLOSE_VALIDATED_MODE
  [ "$mode" = close ] || mode_flags=(--retain)
  args=("${FM_BACKLOG_CLOSE_VALIDATED_ARGS[@]+"${FM_BACKLOG_CLOSE_VALIDATED_ARGS[@]}"}")
  if [ "${args[0]-}" = --note ] && [ "${args[1]-}" = local%20main ]; then
    args[1]="local main"
  fi
  meta="$state/$id.meta"
  if [ -e "$meta" ] || [ -L "$meta" ]; then
    if ! fm_backlog_record_present "$meta" "task record" "$state"; then
      FM_BACKLOG_TRANSITION_ERROR="unsafe interrupted task record at $meta"
      return 1
    fi
    fm_backlog_meta_spawn_gen "$meta" "$state" || return 1
    meta_spawn_gen=$FM_BACKLOG_META_SPAWN_GEN
    if [ "$meta_spawn_gen" != "$marker_spawn_gen" ]; then
      fm_backlog_close_marker_remove "$marker" "$state" || return 1
      FM_BACKLOG_CLOSE_REPLAY_RESULT=stale
      return 0
    fi
    fm_backlog_close_marker_mark_cleanup_incomplete "$state" "$marker" "$id" "$data" \
      "$marker_spawn_gen" "${mode_flags[@]+"${mode_flags[@]}"}" "${args[@]+"${args[@]}"}" \
      || return 1
    cleanup_incomplete=1
  else
    meta=
  fi
  if fm_backlog_row_probe "$data" "$id"; then
    row_state=$FM_BACKLOG_ROW_STATE
    if [ "${row_state%% *}" != "done" ] && [ "$FM_BACKLOG_ROW_HOLD_KIND" = captain ]; then
      mode=retain
    fi
  else
    if [ "$FM_BACKLOG_ROW_RESULT" != not_found ]; then
      FM_BACKLOG_TRANSITION_ERROR=$FM_BACKLOG_ROW_ERROR
      return 1
    fi
    row_state=
  fi
  case "${row_state%% *}:$mode" in
    done:retain) result=answered ;;
    :*) result=stale ;;
    *)
      if [ "${row_state%% *}:$mode" = done:close ]; then
        fm_backlog_record_completion "$data" "$id" --recover-completion "${args[@]+"${args[@]}"}"
      fi
      fm_backlog_apply_close "$mode" "$data" "$id" "${args[@]+"${args[@]}"}" || return 1
      if [ "$mode" = close ]; then result=closed; else result=retained; fi
      [ "$cleanup_incomplete" = 0 ] || result=${result}_incomplete
      ;;
  esac
  [ -z "$meta" ] || fm_backlog_record_remove "$meta" "the interrupted task record" "$state" || return 1
  fm_backlog_close_marker_remove "$marker" "$state" || return 1
  FM_BACKLOG_CLOSE_REPLAY_RESULT=$result
}
