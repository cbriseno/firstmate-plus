#!/usr/bin/env bash
# fm-timeout-lib.sh - the single owner of bounded command execution.
#
# Sourced, never executed. Provides one hard-bound runner so no caller has to
# re-derive the coreutils/BSD/perl selection, and so every bounded call in this
# repo agrees on what "the bound was hit" means.
#
#   fm_timeout_mechanism
#       Prints the mechanism fm_run_timed will use on this host: "timeout",
#       "gtimeout", "perl", or "bash". Set FM_TIMEOUT_MECHANISM_OVERRIDE=bash
#       to force the dependency-free fallback. An omp shell defines timeout as
#       a builtin; command -v reports that builtin, and invoking the name runs
#       it. timeout and gtimeout are selected only when type -P yields an
#       executable path, and that path is what fm_run_timed and fm_exec_timed
#       invoke, so a builtin or function of the same name cannot shadow the
#       runner. The perl and bash fallbacks are unchanged.
#
#   fm_run_timed <seconds> <command> [args...]
#       Runs the command with a hard bound. Exit status is the command's own,
#       except 124, which means the bound was hit (GNU timeout's convention,
#       reproduced by the perl and bash fallbacks), and a command killed by
#       signal n, which reports 128+n on every mechanism - so a SIGKILLed child
#       is 137 and a SIGTERMed one 143, never the 0 a caller would read as
#       success. A signal-death status the wrapper records while the runner
#       already reports the bound is the bound's own TERM, not the command's
#       exit, and is reported as 124 too. Only 137 raised by GNU/BSD timeout's
#       own KILL escalation, with no status recorded by the bounded command,
#       also collapses into 124: there it means the bound fired, not that the
#       command chose to die.
#
#   fm_exec_timed <seconds> <grace-seconds> <command> [args...]
#       Replaces the calling shell with the bounded command, so it must be the
#       last command of a subshell: the bound kills the command, not the
#       caller. The command runs in its own process group; TERM goes to that
#       group at the bound, and KILL once <grace-seconds> more have passed,
#       for a command that ignores TERM or is mid-way through work it will not
#       abandon. A TERM, INT, or HUP delivered to the bounding process is
#       forwarded to the group and starts the same grace. The perl watchdog
#       also starts that escalation when its own parent dies before it could
#       be signalled (an owner torn down by an outer group-kill cannot leave
#       the bounded subtree orphaned behind it). The owner is captured before
#       the watchdog starts: FM_EXEC_TIMED_OWNER_PID when the caller names it,
#       else the calling script ($$) when fm_exec_timed runs in a subshell,
#       else the shell's parent. The escalation starts once that owner is gone
#       or the watchdog's parent changes, so an owner that dies while the
#       watchdog is still starting is detected too. The timeout/gtimeout
#       fallback does not track the owner: it bounds the command only by its
#       deadline and grace, so owner death alone does not stop the command.
#       FM_EXEC_TIMED_OWNER_PID=none opts a detached job out of owner tracking;
#       the deadline and signal forwarding still apply.
#       Exit status is the command's own, except 124 (the bound was hit) or
#       137 (GNU timeout's status when its KILL had to fire); fm_timed_out
#       accepts both. The seconds and grace values must be positive integers
#       (125 otherwise). The perl watchdog is
#       preferred: once termination has begun it also KILLs whatever the group
#       left behind, so a descendant that outlives the command and holds its
#       output cannot keep a capturing caller waiting, and GNU timeout, the
#       fallback, cannot be followed by that reap from a replaced shell. A
#       descendant that moves into a process group of its own is outside both
#       signals and the reap (the Claude and Pi CLIs do this for every tool
#       command they run), so it ends only through the command's own TERM
#       handling; that is what the grace is for, and a command KILLed after
#       the grace can leave such a descendant running. With
#       no perl, timeout, or gtimeout on the host it refuses with 127 rather
#       than run unbounded: there is no bash fallback, because a monitor-mode
#       watchdog cannot replace the caller.
#
#   fm_timed_out <status>
#       0 iff <status> is how fm_run_timed or fm_exec_timed reports the bound.
#
#   fm_scratch_sweep <dir> <prefix>
#       Removes <dir>/<prefix>.<pid>.* scratch whose owner has provably ended,
#       so whoever next uses that kind of scratch frees what a killed owner
#       left behind. Scratch named before owners were recorded is removed
#       once a day old. fm_scratch_owner_gone owns the identity test.
#
#   fm_load_scaled_seconds <seconds>
#       Prints <seconds> multiplied by how many times the 1-minute load average
#       exceeds the core count (rounded up, between 1 and 4). A loaded host
#       needs longer for the same recoverable work, so default bounds that
#       are not an explicit operator choice call this. An unreadable load or
#       core count prints <seconds> unchanged.
#
# fm_run_timed sends TERM at the bound and KILL FM_TIMEOUT_GRACE seconds later
# (default 5), long enough under load for TERM traps to remove scratch.
#
# A non-positive bound is not a bound: `timeout 0` and the perl fallback's
# `alarm 0` both disable the deadline, so callers must reject 0 before calling.
#
# All four fm_run_timed mechanisms terminate the whole process GROUP, not just
# the direct child, so a hung grandchild (a vendor CLI spawned by a wrapper
# script, a git fetch spawned by a sweep) cannot outlive the bound. GNU/BSD
# `timeout` does this by default because it does not run the command in the
# foreground process group; the perl fallback does it explicitly with setpgrp
# plus a negative pid, and the bash fallback uses monitor mode to give the
# bounded child its own process group before signaling its negative pid.
set -u

# Every bounded call used to fork three subshells to find its runner and one
# for its grace, so a sweep of sixty tasks paid hundreds of processes before any
# work. The lookup is kept per process for the PATH it was made with; a found
# runner is used only while it is still executable.
_FM_TIMEOUT_PATH_FOR=
_FM_TIMEOUT_PATH_SET=0
_FM_TIMEOUT_PATH=

# Set _FM_TIMEOUT_PATH to the PATH path of timeout, else gtimeout, when that
# path is executable; empty when neither is.
_fm_timeout_path_resolve() {
  local name timeout_path
  if [ "$_FM_TIMEOUT_PATH_SET" = 1 ] && [ "$_FM_TIMEOUT_PATH_FOR" = "${PATH-}" ] &&
    { [ -z "$_FM_TIMEOUT_PATH" ] || [ -x "$_FM_TIMEOUT_PATH" ]; }; then
    return 0
  fi
  _FM_TIMEOUT_PATH=
  for name in timeout gtimeout; do
    timeout_path=$(type -P "$name" 2>/dev/null) || true
    if [ -n "$timeout_path" ] && [ -x "$timeout_path" ]; then
      _FM_TIMEOUT_PATH=$timeout_path
      break
    fi
  done
  _FM_TIMEOUT_PATH_FOR=${PATH-}
  _FM_TIMEOUT_PATH_SET=1
}

# Print the PATH path of timeout, else gtimeout, when that path is executable.
fm_external_timeout_path() {
  _fm_timeout_path_resolve
  [ -n "$_FM_TIMEOUT_PATH" ] || return 1
  printf '%s\n' "$_FM_TIMEOUT_PATH"
}

# Set _FM_TIMEOUT_MECHANISM to what fm_timeout_mechanism prints.
_fm_timeout_mechanism_resolve() {
  if [ "${FM_TIMEOUT_MECHANISM_OVERRIDE:-}" = bash ]; then
    _FM_TIMEOUT_MECHANISM=bash
    return 0
  fi
  _fm_timeout_path_resolve
  if [ -n "$_FM_TIMEOUT_PATH" ]; then
    _FM_TIMEOUT_MECHANISM=${_FM_TIMEOUT_PATH##*/}
  elif command -v perl >/dev/null 2>&1; then
    _FM_TIMEOUT_MECHANISM=perl
  else
    _FM_TIMEOUT_MECHANISM=bash
  fi
}

fm_timeout_mechanism() {
  local _FM_TIMEOUT_MECHANISM
  _fm_timeout_mechanism_resolve
  printf '%s\n' "$_FM_TIMEOUT_MECHANISM"
}

# Set _FM_TIMEOUT_GRACE to what fm_timeout_grace prints.
_fm_timeout_grace_resolve() {
  case "${FM_TIMEOUT_GRACE:-}" in
    '' | 0* | *[!0-9]*) _FM_TIMEOUT_GRACE=5 ;;
    *) _FM_TIMEOUT_GRACE=$FM_TIMEOUT_GRACE ;;
  esac
}

fm_timeout_grace() {
  local _FM_TIMEOUT_GRACE
  _fm_timeout_grace_resolve
  printf '%s\n' "$_FM_TIMEOUT_GRACE"
}

fm_load_scaled_seconds() {  # <seconds>
  local base=$1 load cores whole=0 factor=1
  case "$base" in '' | *[!0-9]*) printf '%s\n' "$base"; return 0 ;; esac
  if [ -n "${FM_LOAD_SCALE_SAMPLE:-}" ]; then  # "<load1> <cores>", for tests
    load=${FM_LOAD_SCALE_SAMPLE%% *} cores=${FM_LOAD_SCALE_SAMPLE##* }
  elif [ "$(uname -s 2>/dev/null)" = Darwin ]; then
    load=$(sysctl -n vm.loadavg 2>/dev/null | tr -d '{}' | awk '{print $1}')
    cores=$(sysctl -n hw.logicalcpu 2>/dev/null)
  else
    load=$(awk '{print $1}' /proc/loadavg 2>/dev/null)
    cores=$(getconf _NPROCESSORS_ONLN 2>/dev/null)
  fi
  case "$load" in [0-9]*) ;; *) printf '%s\n' "$base"; return 0 ;; esac
  case "$cores" in '' | *[!0-9]* | 0) printf '%s\n' "$base"; return 0 ;; esac
  whole=${load%%.*}
  [ "${load#*.}" != "$load" ] && [ "${load#*.}" != 00 ] && whole=$((whole + 1))
  factor=$(( (whole + cores - 1) / cores ))
  [ "$factor" -ge 1 ] || factor=1
  [ "$factor" -le 4 ] || factor=4
  printf '%s\n' $((base * factor))
}

# fm_scratch_owner_gone <pid> <path>: 0 when the process that created <path>
# has provably ended: no process of ours has that pid, or (Linux) the process
# now holding it started after <path> was last written, so the pid was reused.
# 1 when the owner may be alive; other platforms cannot tell reuse apart.
fm_scratch_owner_gone() {
  local pid=$1 owned=$2 stat btime ticks start mtime value
  case "$pid" in '' | *[!0-9]*) return 1 ;; esac
  kill -0 "$pid" 2>/dev/null || return 0
  [ -r "/proc/$pid/stat" ] && IFS= read -r stat < "/proc/$pid/stat" 2>/dev/null || return 1
  read -r -a stat <<< "${stat##*)}"
  start=${stat[19]:-}
  # Boot time and clock ticks cannot change while this process runs.
  if [ -z "${_FM_SCRATCH_BTIME:-}" ]; then
    while read -r value btime _; do
      [ "$value" != btime ] || { _FM_SCRATCH_BTIME=$btime; break; }
    done 2>/dev/null < /proc/stat
  fi
  [ -n "${_FM_SCRATCH_TICKS:-}" ] || _FM_SCRATCH_TICKS=$(getconf CLK_TCK 2>/dev/null)
  btime=${_FM_SCRATCH_BTIME:-} ticks=${_FM_SCRATCH_TICKS:-}
  mtime=$(stat -c %Y "$owned" 2>/dev/null)
  for value in "$start" "$btime" "$ticks" "$mtime"; do
    case "$value" in '' | *[!0-9]*) return 1 ;; esac
  done
  [ "$ticks" -gt 0 ] && [ $((btime + start / ticks)) -gt "$mtime" ]
}

fm_scratch_sweep() {  # <dir> <prefix>
  local sweep_dir=$1 sweep_prefix=$2 sweep_path sweep_name
  for sweep_path in "$sweep_dir/$sweep_prefix".*; do
    [ -O "$sweep_path" ] && [ ! -L "$sweep_path" ] || continue
    sweep_name=${sweep_path##*/}
    sweep_name=${sweep_name#"$sweep_prefix".}
    case "${sweep_name%%.*}" in
      "$sweep_name" | '' | *[!0-9]*) [ -n "$(find "$sweep_path" -maxdepth 0 -mmin +1440 2>/dev/null)" ] || continue ;;
      *) fm_scratch_owner_gone "${sweep_name%%.*}" "$sweep_path" || continue ;;
    esac
    rm -rf -- "$sweep_path" 2>/dev/null || true
  done
}

fm_run_bash_timeout() {
  local seconds=$1 command_status deadline_status child_pid watchdog_pid command_rc recorded_rc monitor_was_on=0
  local _FM_TIMEOUT_GRACE
  shift
  _fm_timeout_grace_resolve
  command_status=$(mktemp "${TMPDIR:-/tmp}/fm-bash-timeout-command.XXXXXX" 2>/dev/null) || return 124
  deadline_status="${command_status}.deadline"
  case $- in *m*) monitor_was_on=1 ;; esac
  set -m
  (
    set +m
    "$@"
    command_rc=$?
    printf '%s\n' "$command_rc" > "$command_status"
    exit "$command_rc"
  ) &
  child_pid=$!
  (
    set +m
    # A command can supply its own short-poll helpers on PATH. Its clock
    # must not shorten the watchdog deadline or the termination grace.
    # Bash 3.2 consults inherited cached paths even for command -p.
    # Clear that cache only inside this private watchdog.
    hash -r
    command -p sleep "$seconds"
    printf 'expired\n' > "$deadline_status"
    kill -TERM -- "-$child_pid" 2>/dev/null || true
    command -p sleep "$_FM_TIMEOUT_GRACE"
    kill -KILL -- "-$child_pid" 2>/dev/null || true
    exit 124
  ) &
  watchdog_pid=$!
  [ "$monitor_was_on" -eq 1 ] || set +m

  if wait "$child_pid" 2>/dev/null; then
    command_rc=0
  else
    command_rc=$?
  fi
  if [ -s "$deadline_status" ]; then
    wait "$watchdog_pid" 2>/dev/null || true
    command_rc=124
  else
    kill -TERM -- "-$watchdog_pid" 2>/dev/null || kill "$watchdog_pid" 2>/dev/null || true
    wait "$watchdog_pid" 2>/dev/null || true
    recorded_rc=
    { IFS= read -r recorded_rc < "$command_status"; } 2>/dev/null || true
    case "$recorded_rc" in ''|*[!0-9]*) ;; *) command_rc=$recorded_rc ;; esac
  fi
  rm -f "$command_status" "$deadline_status" 2>/dev/null || true
  return "$command_rc"
}

fm_run_external_timeout() {
  local runner=$1 seconds=$2 status_file runner_pid runner_rc command_rc _FM_TIMEOUT_GRACE
  shift 2
  _fm_timeout_grace_resolve
  # The owner pid is read here: inside $(...) BASHPID names the subshell.
  local owner=${BASHPID:-$$}
  fm_scratch_sweep "${TMPDIR:-/tmp}" fm-timeout-status
  status_file=$(mktemp "${TMPDIR:-/tmp}/fm-timeout-status.$owner.XXXXXX" 2>/dev/null) || return 124
  # Run the executable path asynchronously (never a bare name: that is the omp
  # timeout builtin, and backgrounding it leaves $! empty) so its pid - also
  # the process-group id created by GNU/BSD timeout without --foreground -
  # remains available for cleanup.
  # A shell wrapper can exit promptly on TERM while one of its descendants
  # ignores TERM; timeout then considers the command finished and does not send
  # its configured KILL. Explicitly reap that leftover group on a real timeout.
  # shellcheck disable=SC2016  # Expansion is deliberately deferred to the child shell.
  "$runner" -k "$_FM_TIMEOUT_GRACE" "$seconds" bash -c '
    status_file=$1
    shift
    "$@"
    command_rc=$?
    printf "%s\n" "$command_rc" > "$status_file"
    exit "$command_rc"
  ' _ "$status_file" "$@" &
  runner_pid=$!
  if wait "$runner_pid"; then
    runner_rc=0
  else
    runner_rc=$?
  fi
  command_rc=
  { IFS= read -r command_rc < "$status_file"; } 2>/dev/null || true
  rm -f "$status_file" 2>/dev/null || true
  case "$command_rc" in
    ''|*[!0-9]*) ;;
    *)
      if [ "$command_rc" -le 255 ]; then
        case "$runner_rc" in
          124) [ "$command_rc" -lt 128 ] && return "$command_rc" ;;
          *) return "$command_rc" ;;
        esac
      fi
      ;;
  esac
  case "$runner_rc" in
    124|137)
      # Test suites may need to finish their TERM traps before group cleanup.
      # Other callers kill leftovers immediately so they cannot keep acting.
      if [ "${FM_TIMEOUT_WAIT_CLEANUP:-0}" = 1 ]; then
        local waited=0 grace_ticks
        grace_ticks=$(( $(fm_load_scaled_seconds "$_FM_TIMEOUT_GRACE") * 10 ))
        while kill -0 -- "-$runner_pid" 2>/dev/null && [ "$waited" -lt "$grace_ticks" ]; do
          sleep 0.1
          waited=$((waited + 1))
        done
      fi
      kill -KILL -- "-$runner_pid" 2>/dev/null || true
      return 124
      ;;
    *) return "$runner_rc" ;;
  esac
}

fm_run_timed() {  # <seconds> <command...>
  local seconds=$1 _FM_TIMEOUT_MECHANISM _FM_TIMEOUT_GRACE
  shift
  if [ -n "${FM_TIMEOUT_ACTIVE_RESULT:-}" ]; then
    fm_run_active_timed "$seconds" "$@"
    return
  fi
  _fm_timeout_mechanism_resolve
  case "$_FM_TIMEOUT_MECHANISM" in
    timeout|gtimeout)
      [ -n "$_FM_TIMEOUT_PATH" ] || return 127
      fm_run_external_timeout "$_FM_TIMEOUT_PATH" "$seconds" "$@"
      ;;
    perl)
      _fm_timeout_grace_resolve
      perl -e 'my $t = shift; my $g = shift; my $pid = fork; die "fork failed" unless defined $pid; if (!$pid) { setpgrp(0, 0); exec @ARGV } local $SIG{ALRM} = sub { kill "TERM", -$pid; select undef, undef, undef, $g; kill "KILL", -$pid; exit 124 }; alarm $t; waitpid $pid, 0; exit(($? & 127) ? 128 + ($? & 127) : $? >> 8)' \
        "$seconds" "$_FM_TIMEOUT_GRACE" "$@"
      ;;
    bash) fm_run_bash_timeout "$seconds" "$@" ;;
    *) return 124 ;;
  esac
}

# A suite gets its own clock of CPU opportunity. During measured Linux
# scheduler stalls, charge the estimated runnable share instead of stopping
# the clock. Without stall data, estimate the share from load and core count.
# Only the watchdog writes the verdict, so a command exit of 124 cannot requeue.
fm_run_active_timed() {
  python3 -c '
import os, signal, subprocess, sys, time

limit, grace = map(int, sys.argv[1:3])
result = os.environ.pop("FM_TIMEOUT_ACTIVE_RESULT")
admission = os.environ.pop("FM_TIMEOUT_ADMISSION_FILE", "")
allowance = int(os.environ.pop("FM_TIMEOUT_ADMISSION_SECONDS", "0")) if admission else 0
credited = 0
sample = os.environ.get("FM_LOAD_SCALE_SAMPLE")
cores = len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else (os.cpu_count() or 1)

def cpu_stall():
    if admission:
        return None
    if sys.platform == "linux" and not sample:
        try:
            with open("/proc/pressure/cpu") as pressure:
                return int(pressure.readline().rsplit("total=", 1)[1]) / 1e6
        except (OSError, IndexError, ValueError):
            pass
    return None

def available(elapsed, previous, current):
    try:
        load, count = map(float, sample.split()) if sample else (os.getloadavg()[0], cores)
        share = min(1, max(1, count) / max(load, 1))
    except (OSError, ValueError):
        return elapsed  # Unknown pressure cannot justify a retry.
    if previous is None or current is None:
        return elapsed * share
    stalled = min(elapsed, max(0, current - previous))
    return elapsed - stalled * (1 - share)

def send_group(sig):
    try:
        os.killpg(child.pid, sig)
        return True
    except ProcessLookupError:
        return False

def cancel(sig, _frame):
    send_group(sig)
    raise SystemExit(128 + sig)

start = last = time.monotonic()
previous = cpu_stall()
child = subprocess.Popen(sys.argv[3:], start_new_session=True, restore_signals=False)
for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
    signal.signal(sig, cancel)
active = 0
admitted = False
try:
    while True:
        try:
            status = child.wait(timeout=max(0.1, min(1, limit - active)))
            sys.exit(status if status >= 0 else 128 - status)
        except subprocess.TimeoutExpired:
            now, current = time.monotonic(), cpu_stall()
            if admission:
                # Strict wall time outside an explicitly observed admission
                # wait. Missing or malformed progress never pauses the bound.
                if not admitted and credited < allowance:
                    try:
                        fd = os.open(admission, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
                        try:
                            phase = os.read(fd, 16)
                        finally:
                            os.close(fd)
                    except OSError:
                        phase = b""
                    if phase == b"queued\n":
                        credited = min(allowance, credited + now - last)
                    elif phase in (b"admitted\n", b"finished\n"):
                        admitted = True
                active = now - start - credited
            else:
                active += available(now - last, previous, current)
            last, previous = now, current
        if active >= limit and child.poll() is None:
            with open(result, "w") as verdict:
                verdict.write("pressure\n" if not admission and active < (last - start) * 0.8 else "timeout\n")
            send_group(signal.SIGTERM)
            sys.exit(124)
finally:
    if child.returncode is None:
        until = time.monotonic() + grace
        while send_group(0) and time.monotonic() < until:
            child.poll()
            time.sleep(0.05)
        send_group(signal.SIGKILL)
        child.wait()
' "$1" "$(fm_timeout_grace)" "${@:2}"
}

fm_timed_out() {  # <status>
  case ${1:-} in
    124 | 137) return 0 ;;
  esac
  return 1
}

# The perl watchdog forks the command into its own process group (both sides
# call setpgid, so the group exists before either can signal it) and polls
# waitpid(WNOHANG) against wall-clock deadlines rather than using alarm+die,
# which keeps the bound off perl's platform-dependent syscall-restart signal
# semantics and off the drift of counting sleep intervals.
fm_exec_timed() {  # <seconds> <grace-seconds> <command...>
  local seconds=${1:-} grace=${2:-} value owner timeout_path
  for value in "$seconds" "$grace"; do
    case "$value" in
      '' | 0* | *[!0-9]*)
        echo "fm_exec_timed: usage: fm_exec_timed <positive-seconds> <positive-grace-seconds> <command> [args...]" >&2
        exit 125
        ;;
    esac
  done
  shift 2
  if [ "$#" -eq 0 ]; then
    echo "fm_exec_timed: usage: fm_exec_timed <positive-seconds> <positive-grace-seconds> <command> [args...]" >&2
    exit 125
  fi
  owner=${FM_EXEC_TIMED_OWNER_PID:-$$}
  unset FM_EXEC_TIMED_OWNER_PID
  if command -v perl >/dev/null 2>&1; then
    exec perl -MPOSIX=WNOHANG,setpgid -MTime::HiRes=time -e '
      my ($bound, $grace, $owner, $shell_parent) = (shift, shift, shift, shift);
      # exec preserves the shell PID, including in Bash 3.2 subshells where
      # BASHPID is unavailable. Keep the pre-exec parent for startup races.
      my $track_owner = $owner ne "none";
      $owner = $shell_parent if $track_owner && $owner == $$;
      my $parent = getppid();
      my ($pid, $pending, $kill_at, $timed_out) = (0, "", 0, 0);
      for my $sig (qw(TERM INT HUP)) {
        $SIG{$sig} = sub {
          if ($pid) { kill $sig, -$pid } else { $pending = $sig }
          $kill_at ||= time + $grace;
        };
      }
      my $child = fork;
      exit 127 unless defined $child;
      if ($child == 0) {
        $SIG{$_} = "DEFAULT" for qw(TERM INT HUP);
        setpgid(0, 0);
        exec @ARGV;
        exit 127;
      }
      setpgid($child, $child);
      $pid = $child;
      kill $pending, -$pid if $pending;
      my $deadline = time + $bound;
      sub finish {
        my $status = shift;
        kill "KILL", -$pid if $kill_at;
        exit 124 if $timed_out;
        exit(($status & 127) ? 128 + ($status & 127) : $status >> 8);
      }
      while (1) {
        my $done = waitpid $pid, WNOHANG;
        finish($?) if $done == $pid;
        exit 127 if $done == -1;
        if ($kill_at) {
          if (time >= $kill_at) {
            kill "KILL", -$pid;
            waitpid $pid, 0;
            finish($?);
          }
        } elsif (time >= $deadline) {
          $timed_out = 1;
          $kill_at = time + $grace;
          kill "TERM", -$pid;
        } elsif ($track_owner && (getppid() != $parent || !kill(0, $owner))) {
          $kill_at = time + $grace;
          kill "TERM", -$pid;
        }
        select undef, undef, undef, 0.05;
      }
    ' -- "$seconds" "$grace" "$owner" "$PPID" "$@"
  elif timeout_path=$(fm_external_timeout_path); then
    exec "$timeout_path" -k "$grace" "$seconds" "$@"
  fi
  printf 'fm_exec_timed: cannot bound %s within %ss: none of perl, timeout, or gtimeout is available\n' "${1##*/}" "$seconds" >&2
  exit 127
}
