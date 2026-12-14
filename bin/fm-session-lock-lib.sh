#!/usr/bin/env bash
# Shared session-lock harness identity.
#
# ONE owner of the "which verified-harness process holds this home's session
# lock, and does the current process run inside that same session?" decision.
# bin/fm-lock.sh uses it to acquire and inspect state/.lock and its
# state/.lock-session sidecar; bin/fm-claude-stop-autoarm.sh uses it to prove a
# Stop hook fires inside the lock-owning primary session before it may arm or
# rewake. Two signals decide ownership, either one sufficient: the recorded pid
# is a member of this process's contiguous harness ancestry, or the trusted
# Claude session id below matches the id recorded beside a live lock. Neither
# signal ever fails open: no id, no sidecar, an untrusted id, or a different
# recorded id leaves the ancestry verdict exactly as it was.
# This file is sourced by scripts and has no side effects on source.

FM_HARNESS_RE='claude|codex'

# The same harnesses as exact executable names. Keep in sync with
# FM_HARNESS_RE. Used only for the stricter path evidence below, where the
# loose regex would also match ordinary firstmate paths such as
# bin/fm-claude-stop-autoarm.sh.
FM_HARNESS_NAMES=(claude codex)

# Cache only inside a hook shell and its Bash subshells. A separately invoked
# script must prove its own ancestry, never import a lock verdict from its env.
unset _FM_HARNESS_HOOK_ANCESTRY

# Print the exact harness name carried by executable path $1 - its own basename
# or any directory component - or return 1.
#
# This exists because Claude Code's native installer names the per-session
# executable by its version (~/.local/share/claude/versions/2.1.220), so the
# basename identifies nothing while the install path still says claude. Matching
# whole path components only is what keeps that widening safe: an ordinary path
# such as bin/fm-claude-stop-autoarm.sh or ~/.claude/hooks/notify.sh has no
# "claude" component and is correctly not a harness process.
fm_harness_path_name() {  # <path>
  local path=$1 name
  [ -n "$path" ] || return 1
  for name in "${FM_HARNESS_NAMES[@]}"; do
    case "/$path/" in
      */"$name"/*) printf '%s' "$name"; return 0 ;;
    esac
  done
  return 1
}

# Portable single-pid process introspection.
#
# procps/BSD `ps -o comm=/args=/ppid=` custom-format columns are the primary
# path and cover Linux and macOS. Cygwin's ps, which Git for Windows ships, has
# no -o option at all and exits with "unknown option -- o", so the primary path
# fails outright there and the ancestry walk aborts on its first hop. The
# fallbacks parse Cygwin's fixed columns instead:
#   ps -p PID     PID PPID PGID WINPID TTY UID STIME COMMAND   (executable path)
#   ps -f -p PID  UID PID PPID TTY STIME COMMAND               (full argv)
# A genuinely dead or inaccessible pid still fails both paths, so this widens
# nothing: it only stops a supported platform from failing on ps syntax alone.
fm_ps_comm() {  # <pid> -> executable name or path
  local pid=$1 out
  out=$(ps -o comm= -p "$pid" 2>/dev/null) && [ -n "$out" ] && { printf '%s' "$out"; return 0; }
  out=$(ps -p "$pid" 2>/dev/null | awk 'NR == 2 { for (i = 8; i <= NF; i++) printf "%s%s", (i > 8 ? " " : ""), $i; exit }')
  [ -n "$out" ] || return 1
  printf '%s' "$out"
}

fm_ps_args() {  # <pid> -> full command line
  local pid=$1 out
  out=$(ps -o args= -p "$pid" 2>/dev/null) && [ -n "$out" ] && { printf '%s' "$out"; return 0; }
  out=$(ps -f -p "$pid" 2>/dev/null | awk 'NR == 2 { for (i = 6; i <= NF; i++) printf "%s%s", (i > 6 ? " " : ""), $i; exit }')
  [ -n "$out" ] || return 1
  printf '%s' "$out"
}

fm_ps_ppid() {  # <pid> -> parent pid
  local pid=$1 out
  out=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ') && [ -n "$out" ] && { printf '%s' "$out"; return 0; }
  out=$(ps -f -p "$pid" 2>/dev/null | awk 'NR == 2 { print $3; exit }')
  [ -n "$out" ] || return 1
  printf '%s' "$out"
}

# True when the process described by command name $1 and full argument string $2
# is a verified harness. Sets FM_HARNESS_NAME for ancestry and lock inspection.
#
# Evidence, in order:
#   1. the basename of the reported command name, against FM_HARNESS_RE.
#   2. an exact harness component in that command path or in argv[0]. Both are
#      needed because the two platforms report different things: macOS reports
#      argv[0] in `ps -o comm=`, while procps on Linux reports the kernel exec
#      name and ignores argv[0] entirely, so a version-named Claude Code binary
#      is identified by its install path on macOS and by argv[0] on Linux.
#   3. a bare interpreter (node, python) running a harness script path.
FM_HARNESS_NAME=
fm_harness_process_matches() {  # <comm> <args>
  local comm=$1 args=$2 base argv0 name
  FM_HARNESS_NAME=
  base=${comm##*/}
  if [[ $base =~ $FM_HARNESS_RE ]]; then
    case "$base" in *claude*) FM_HARNESS_NAME=claude ;; *) FM_HARNESS_NAME=codex ;; esac
    return 0
  fi
  # The opt-in controlled application is a session owner, not a tool shell.
  case "$base:$args" in
    [pP]ython*:"${args%% *} ${BASH_SOURCE[0]%/*}/fm-claude-coordinator.py "*)
      FM_HARNESS_NAME=coordinator
      return 0
      ;;
  esac
  argv0=${args%% *}
  if name=$(fm_harness_path_name "$comm") || name=$(fm_harness_path_name "$argv0"); then
    FM_HARNESS_NAME=$name
    return 0
  fi
  # Bare interpreter (e.g. node): match the harness name in its script path.
  case "$comm" in
    *node*|*python*)
      if [[ $args =~ $FM_HARNESS_RE ]]; then
        case "$args" in *claude*) FM_HARNESS_NAME=claude ;; *) FM_HARNESS_NAME=codex ;; esac
        return 0
      fi
      ;;
  esac
  return 1
}

# --- Windows process-boundary bridge -----------------------------------------
#
# On Cygwin (Git for Windows) the harness is a native Windows process, and the
# parent link from a shell it spawns does NOT cross the Cygwin boundary: Cygwin
# reports that shell's PPID as 1. So no amount of walking ppid can ever reach the
# harness, and the contiguous-run model below cannot be satisfied by the Cygwin
# process table alone. The Windows process table does hold the real parent chain,
# and `ps -W` lists Windows processes keyed by WINPID, so identity is recovered
# from there instead.
#
# Windows pids live in a DIFFERENT namespace from Cygwin pids: `kill -0` on a
# Windows pid reports "No such process" even while that process is running, and a
# Windows pid can collide with an unrelated live Cygwin pid. A bare number is
# therefore ambiguous and unsafe to store. Every pid resolved through this bridge
# is tagged, which makes the namespace explicit for readers and makes the value
# non-numeric so that any consumer treating it as a Cygwin pid - including a
# future `kill` - refuses it instead of acting on the wrong process.
FM_WIN_PID_PREFIX='win:'

# True on a Cygwin-family userspace, where the boundary above applies.
fm_win_boundary_applies() {
  case "$(uname -s 2>/dev/null)" in
    CYGWIN*|MINGW*|MSYS*) return 0 ;;
  esac
  return 1
}

# Strip the namespace tag from $1, or return 1 when $1 is not a tagged pid.
# The tag is only meaningful where the boundary applies; anywhere else it is
# rejected exactly like any other non-numeric lock value.
fm_win_untag_pid() {  # <pid>
  local winpid
  case "$1" in
    "$FM_WIN_PID_PREFIX"*) winpid=${1#"$FM_WIN_PID_PREFIX"} ;;
    *) return 1 ;;
  esac
  case "$winpid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  fm_win_boundary_applies || return 1
  printf '%s' "$winpid"
}

# True when $1 is a well-formed session-lock identity: a local pid, or a tagged
# Windows pid. Every reader of state/.lock decides "is this value usable at all"
# through this one predicate, because the readers are spread across several
# scripts and a private numeric test in any one of them silently rejects a valid
# holder - which reads as "startup never completed" and repeats the whole
# sequence on every clear or compact.
fm_session_pid_valid() {  # <value>
  fm_win_untag_pid "$1" >/dev/null && return 0
  case "$1" in
    ''|*[!0-9]*) return 1 ;;
  esac
  return 0
}

# Windows command paths are backslash-separated and .exe-suffixed, neither of
# which the path-component matcher above understands. Normalizing here is what
# keeps that matcher's whole-component safety intact: without it the harness
# regex would fall back to matching the entire unsplit path, so an unrelated
# C:\claude-notes\tool.exe would read as a harness process.
fm_win_normalize_command() {  # <windows path>
  local path=${1//\\//}
  printf '%s' "${path%.exe}"
}

# Print the normalized executable path of live Windows process $1, or return 1.
# Presence in `ps -W` is also this bridge's liveness test, because kill -0 cannot
# answer that question across the namespace boundary.
fm_win_command() {  # <winpid>
  local winpid=$1 table out
  case "$winpid" in
    ''|*[!0-9]*) return 2 ;;
  esac
  # Return 1 only when a readable table proves the pid absent, and 2 when the
  # table itself could not be read, so a caller can tell gone from unknown.
  table=$(ps -W 2>/dev/null) || return 2
  case "$table" in
    *WINPID*) ;;
    *) return 2 ;;
  esac
  out=$(printf '%s\n' "$table" | awk -v w="$winpid" '$4 == w { for (i = 8; i <= NF; i++) printf "%s%s", (i > 8 ? " " : ""), $i; exit }')
  [ -n "$out" ] || return 1
  fm_win_normalize_command "$out"
}

# Environment variables through which a verified harness publishes the pid of
# its own session process. Extend only with a variable confirmed to name the
# session-long harness process on Windows, because the identity check below is
# only as narrow as this table.
#
# Walking the real Windows parent chain is deliberately NOT the fallback here.
# Two properties of this platform make it unusable for identity:
#   - MSYS emulates exec by spawning a fresh Windows process and exiting the old
#     one, so intermediate shells vanish constantly and a child's recorded parent
#     is routinely a pid that no longer exists. The chain simply breaks.
#   - Windows never reparents an orphan, so that dangling parent id stays on the
#     child and Windows is free to reissue it. Following it can therefore land on
#     an unrelated live process and bind a home's session lock to it, which is
#     the wrong-process-binding failure this file exists to prevent.
# A harness that publishes nothing is reported as unresolved instead, which
# leaves the session read-only exactly as before - the safe direction.
#
# CLAUDE_PID is inherited by every process a Claude pane starts, so it is taken
# only together with the CLAUDE_CODE_SESSION_ID Claude publishes beside it. That
# id is then trusted and recorded beside the lock, and a /clear re-key under the
# same pid refreshes it as on POSIX. A non-Claude primary hand-started from a
# Claude pane inherits both values and still resolves as that Claude session; no
# environment signal tells the two apart there.
FM_WIN_HARNESS_PID_VARS=(CLAUDE_PID)

# Print this session's harness as one tagged Windows pid, or return 1.
#
# The published pid is a claim, not evidence, so it is never trusted on its own:
# it is confirmed against the Windows process table, and accepted only when that
# pid is still live AND its executable independently identifies a verified
# harness by the same rules every other platform uses. A value that is absent,
# malformed, stale, or naming a non-harness process is discarded rather than
# used, so a wrong or recycled pid fails closed instead of binding the lock.
fm_win_harness_ancestry_pids() {
  local var winpid comm
  for var in "${FM_WIN_HARNESS_PID_VARS[@]}"; do
    winpid=${!var:-}
    case "$winpid" in
      ''|*[!0-9]*) continue ;;
    esac
    if [ "$var" = CLAUDE_PID ]; then
      case "${CLAUDE_CODE_SESSION_ID:-}" in ''|*$'\n'*|*$'\r'*) continue ;; esac
    fi
    comm=$(fm_win_command "$winpid") || continue
    fm_harness_process_matches "$comm" "$comm" || continue
    printf '%s%s\n' "$FM_WIN_PID_PREFIX" "$winpid"
    return 0
  done
  return 1
}

# Print the current shell's adjacent process rows, innermost first. Use the
# padded headings to keep spaces in macOS's full executable paths. A full
# command column may have been truncated, so read that specific name on demand.
_fm_harness_ancestry_rows() {
  local heading ps_path
  # Linux exposes the same fields in /proc: read them with builtins instead of
  # listing the whole process table for every hook. A ps other than the
  # system's own, such as one placed first on PATH, stays the source.
  if [ -r "/proc/$$/stat" ] && [ -r "/proc/$$/cmdline" ] && hash ps 2>/dev/null; then
    # Bash 3.2 treats [ps] as arithmetic under nounset. Its hash builtin
    # still reports the selected executable, including a PATH override.
    if [ "${BASH_VERSINFO[0]}" -ge 4 ]; then
      ps_path=${BASH_CMDS[ps]-}
    else
      ps_path=$(hash -t ps 2>/dev/null) || ps_path=
    fi
    case "$ps_path" in
      /bin/ps|/usr/bin/ps) _fm_harness_proc_rows; return ;;
    esac
  fi
  printf -v heading '%128s' ''
  LC_ALL=C ps -A -ww -o pid=PID -o ppid=PPID -o "comm=${heading// /C}" -o args=ARGS 2>/dev/null |
    LC_ALL=C awk -v pid="$$" '
      NR == 1 { c = index($0, "CCCC"); a = index($0, "ARGS"); next }
      c && a && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ {
        parent[$1] = $2
        name[$1] = substr($0, c, a - c - 1)
        argv[$1] = substr($0, a)
      }
      END {
        for (i = 0; i < 16 && pid > 0 && pid in parent; i++) {
          comm = name[pid]
          if (!sub(/ +$/, "", comm)) comm = ""
          printf "%s\t%s\t%s\n", pid, comm, argv[pid]
          pid = parent[pid]
        }
      }'
}

# The rows above from /proc, as procps reports them in the C locale: comm is
# the kernel task name; args is the command line without trailing separators,
# each separator or line break as a space, any other control byte as `.` and
# any non-ASCII byte as `?`, or `[comm]` when the command line is empty.
_fm_harness_proc_rows() {
  local pid=$$ hops=0 line comm args part gap started LC_ALL=C
  while [ "$hops" -lt 16 ] && [ "$pid" -gt 0 ]; do
    line=''
    IFS= read -r line 2>/dev/null < "/proc/$pid/stat" || [ -n "$line" ] || return 0
    case "$line" in *') '*) ;; *) return 0 ;; esac
    comm=''
    IFS= read -r comm 2>/dev/null < "/proc/$pid/comm" || [ -n "$comm" ] || return 0
    comm=${comm%"${comm##*[! ]}"}
    args='' gap='' started=0
    while IFS= read -r -d '' part || [ -n "$part" ]; do
      [ "$started" = 0 ] || gap+=' '
      started=1
      [ -z "$part" ] || { args+=$gap$part; gap=''; }
    done 2>/dev/null < "/proc/$pid/cmdline"
    [ -n "$args" ] || args="[$comm]"
    args=${args//$'\n'/ }
    args=${args//[$'\001'-$'\037'$'\177']/.}
    args=${args//[$'\200'-$'\377']/?}
    comm=${comm//[$'\001'-$'\037'$'\177']/.}
    comm=${comm//[$'\200'-$'\377']/?}
    printf '%s\t%s\t%s\n' "$pid" "$comm" "$args"
    line=${line##*') '}
    line=${line#* }
    pid=${line%% *}
    case "$pid" in ''|*[!0-9]*) return 0 ;; esac
    hops=$((hops + 1))
  done
}

# Walk the current process ancestry (up to 16 hops) and print this session's
# contiguous verified-harness ancestry, innermost pid first.
#
# The walk climbs freely until the first harness match, because the caller is
# normally an ordinary shell several levels below its session. After that first
# match it stops at the first non-harness ancestor, so it can never cross a gap
# into an unrelated harness further up the real process tree - for example the
# live session that launched a test as its own subprocess.
#
# For every harness except Claude the innermost match is the session, which is
# where e.g. Pi's shared signed-wrapper ancestry actually holds the lock: a
# "pi-signed" launcher can be the direct parent of the inner "pi" engine pid that
# owns the lock, and the wrapper pid above it is not that owner. Claude Code
# instead runs hooks several levels below the session inside its own nested
# worker chain (hook shell -> claude bg-spare -> claude bg-pty-host -> claude ->
# claude), with no non-harness process between them. Which pid in that run is the
# session cannot be read off the ancestry at all, so the whole contiguous run is
# reported and the callers below decide what they need from it.
fm_harness_ancestry_pids() {
  if [ "${_FM_HARNESS_HOOK_ANCESTRY+x}" ]; then
    [ -n "$_FM_HARNESS_HOOK_ANCESTRY" ] || return 1
    printf '%s\n' "$_FM_HARNESS_HOOK_ANCESTRY"
    return 0
  fi
  local pid=$$ comm args extending=0 printed=0 rows row
  rows=$(_fm_harness_ancestry_rows) || rows=
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
    if [ -n "$rows" ]; then
      row=${rows%%$'\n'*}
      pid=${row%%$'\t'*}
      row=${row#*$'\t'}
      comm=${row%%$'\t'*}
      args=${row#*$'\t'}
      [ -n "$comm" ] || comm=$(fm_ps_comm "$pid") || break
    else
      # Cygwin has no custom-format ps. Keep its existing per-pid fallback.
      comm=$(fm_ps_comm "$pid") || break
      args=$(fm_ps_args "$pid")
    fi
    if fm_harness_process_matches "$comm" "$args"; then
      printf '%s\n' "$pid"
      printed=1
      [ "$FM_HARNESS_NAME" = claude ] || break
      extending=1
    elif [ "$extending" -eq 1 ]; then
      break
    fi
    if [ -n "$rows" ]; then
      case "$rows" in *$'\n'*) rows=${rows#*$'\n'}; continue ;; *) break ;; esac
    fi
    pid=$(fm_ps_ppid "$pid")
    # Examine the top of the chain before stopping. Inside a PID namespace the
    # harness itself is pid 1, so stopping as soon as the next pid is 1 hides the
    # very process this walk exists to find. A host's real pid 1 (init, systemd,
    # launchd) is not harness-shaped, so fm_harness_process_matches rejects it.
    case "$pid" in '' | *[!0-9]*) break ;; esac
    [ "$pid" -ge 1 ] || break
  done
  # A harness living in the same process table is always preferred, so an
  # ordinary POSIX ancestry keeps resolving to plain pids and nothing about the
  # existing platforms changes. The Windows bridge is consulted only after that
  # walk finds nothing, which on Cygwin is what the severed parent link
  # guarantees it will do.
  if [ "$printed" -eq 0 ] && fm_win_boundary_applies; then
    fm_win_harness_ancestry_pids && return 0
  fi
  [ "$printed" -eq 1 ]
}

# Call once in a short-lived hook before repeated ownership checks. An empty
# result is also cached. Long-lived callers keep taking fresh snapshots.
fm_harness_cache_ancestry() {
  [ "${_FM_HARNESS_HOOK_ANCESTRY+x}" ] && return 0
  local pids
  pids=$(fm_harness_ancestry_pids) || pids=
  _FM_HARNESS_HOOK_ANCESTRY=$pids
}

# Print the outermost pid of this session's contiguous harness run for callers
# that need that ancestry identity. This is not necessarily the pid written to
# the session lock: fm_session_lock_anchor_pid owns that choice and uses a
# trusted Claude session's model-loop pid instead. Every non-Claude harness
# reports a single pid, so this remains its innermost match unchanged.
fm_harness_ancestry_pid() {
  local pids
  pids=$(fm_harness_ancestry_pids) || return 1
  _fm_harness_outermost_pid "$pids"
}

# Print the last (outermost) pid of ancestry list $1, or return 1 when empty.
_fm_harness_outermost_pid() {  # <ancestry-pids>
  local pid outermost=''
  while IFS= read -r pid; do
    [ -n "$pid" ] && outermost=$pid
  done <<EOF
$1
EOF
  [ -n "$outermost" ] || return 1
  printf '%s\n' "$outermost"
}

# True when pid $1 is one of the lines of ancestry list $2.
fm_harness_pid_listed() {  # <pid> <ancestry-pids>
  local pid
  while IFS= read -r pid; do
    [ "$pid" = "$1" ] && return 0
  done <<EOF
$2
EOF
  return 1
}

# True when pid $1 is a zombie: it has exited and only its process-table entry
# waits for a parent that never reaps it. kill -0 still succeeds on one, so a
# zombie lock owner would otherwise read as live and wedge every successor.
# A ps that reports no state is no zombie evidence.
fm_pid_zombie() {  # <pid>
  local stat
  stat=$(ps -o stat= -p "$1" 2>/dev/null) || return 1
  stat=${stat#"${stat%%[! ]*}"}
  case "$stat" in Z*) return 0 ;; esac
  return 1
}

# True if $1 is a live process that looks like a verified harness. A zombie is
# not live. A tagged Windows pid is answered from the Windows process table,
# because kill -0 cannot see across that boundary and would report a live
# harness as dead - which would hand a running session's home to a second one.
fm_harness_pid_alive() {
  local pid=$1 comm args winpid
  if winpid=$(fm_win_untag_pid "$pid"); then
    comm=$(fm_win_command "$winpid") || return 1
    fm_harness_process_matches "$comm" "$comm"
    return
  fi
  kill -0 "$pid" 2>/dev/null || return 1
  fm_pid_zombie "$pid" && return 1
  comm=$(fm_ps_comm "$pid") || return 1
  args=$(fm_ps_args "$pid")
  fm_harness_process_matches "$comm" "$args"
}

# --- trusted same-session identity -------------------------------------------
# Claude Code hands every hook and tool shell CLAUDE_CODE_SESSION_ID (the
# session's conversation id) and CLAUDE_PID (the pid of the process running the
# model loop). A background session runs that model loop in a transient helper
# bridged to its front-end by a shared daemon, and when that bridge is recycled
# the contiguous claude-named ancestry from a hook to the recorded lock owner
# breaks while the owner pid stays alive, so ancestry alone reads the session's
# own lock as another live session's. The id is the one identity that survives
# the recycling, so it is accepted as a second ownership signal - but only from
# an environment proven to belong to the current Claude run.
#
# Trust gate: CLAUDE_PID must be a Claude-shaped member of this process's
# contiguous harness ancestry. An id merely retained in a helper environment
# fails that membership and is ignored: a hand-started Pi or codex primary under
# a Claude pane still carries the pane's CLAUDE_CODE_SESSION_ID and CLAUDE_PID,
# and must never own a lock with them. On Windows the ancestry is that tagged
# CLAUDE_PID itself, so this membership is no secondary check there; the
# FM_WIN_HARNESS_PID_VARS comment owns that limitation. Ids are read from the
# environment only, never from ps argv, where prompts and briefs are visible.
#
# A --fork-session successor mints a new id, so it stays a foreign live owner
# until the pre-fork process exits; that is the safe direction and a documented
# non-goal. A plain --resume of a session that is still running in another
# process keeps the same id, and Claude does not refuse it, so both processes
# pass this path and the resumed one re-anchors line 1 onto itself: a known
# double-owner gap. From the lock's side that shape - same id, recorded pid a
# live harness outside this ancestry - is identical to the recycled background
# chain above, so this path cannot tell the two apart. Do not resume a running
# firstmate session.

# Print the Claude session id this process may own with, or return 1. $1 is the
# ancestry list an earlier walk already produced, so a caller that walked once
# need not walk again.
fm_session_lock_trusted_session_id() {  # [<ancestry-pids>]
  local id=${CLAUDE_CODE_SESSION_ID:-} claude_pid=${CLAUDE_PID:-} pids=${1:-} pid comm args
  [ -n "$id" ] || return 1
  case "$id" in *$'\n'*|*$'\r'*) return 1 ;; esac
  case "$claude_pid" in ''|*[!0-9]*) return 1 ;; esac
  if [ -z "$pids" ]; then
    pids=$(fm_harness_ancestry_pids) || return 1
  fi
  while IFS= read -r pid; do
    # On Windows the ancestry is the tagged pid the bridge already confirmed
    # from CLAUDE_PID and this same id, so it is matched in that form.
    case "$pid" in
      "$claude_pid")
        comm=$(ps -o comm= -p "$pid" 2>/dev/null) || return 1
        args=$(ps -o args= -p "$pid" 2>/dev/null)
        fm_harness_process_matches "$comm" "$args" || return 1
        ;;
      "$FM_WIN_PID_PREFIX$claude_pid")
        fm_harness_pid_alive "$pid" || return 1
        ;;
      *) continue ;;
    esac
    [ "$FM_HARNESS_NAME" = claude ] || return 1
    printf '%s\n' "$id"
    return 0
  done <<EOF
$pids
EOF
  return 1
}

# Print the session id recorded beside the lock in state dir $1, or return 1.
# bin/fm-lock.sh is the only writer of state/.lock-session; a missing,
# symlinked, unreadable, or empty sidecar, or one whose first line contains a
# newline or carriage return, is simply no recorded id.
fm_session_lock_recorded_session_id() {  # <state>
  local state=$1 recorded
  [ -f "$state/.lock-session" ] && [ ! -L "$state/.lock-session" ] || return 1
  recorded=$(head -n 1 "$state/.lock-session" 2>/dev/null) || return 1
  [ -n "$recorded" ] || return 1
  case "$recorded" in *$'\n'*|*$'\r'*) return 1 ;; esac
  printf '%s\n' "$recorded"
}

# True when the lock in state dir $1 was recorded by this same Claude session:
# the trusted id equals the id recorded beside the lock. No trusted id, no
# sidecar, or a different recorded id is false.
fm_session_lock_same_session() {  # <state> [<ancestry-pids>]
  local state=$1 trusted recorded
  trusted=$(fm_session_lock_trusted_session_id "${2:-}") || return 1
  recorded=$(fm_session_lock_recorded_session_id "$state") || return 1
  [ "$recorded" = "$trusted" ]
}

# Print the pid bin/fm-lock.sh records on lock line 1 for this session. For a
# Claude session with a trusted id that is CLAUDE_PID, the model-loop process:
# never the shared transient daemon and never a front-end that outlives the
# session, so "recorded pid dead" keeps meaning "session gone" instead of
# wedging a home behind a live daemon whose session died. A replaced background
# helper leaves a dead pid that its own session's next hook reclaims, because
# the sidecar still names that session. Every other session records the
# outermost pid of its contiguous run, exactly as before; a trusted Windows
# session's run is its tagged CLAUDE_PID alone, so it records that tagged pid.
fm_session_lock_anchor_pid() {
  local pids
  pids=$(fm_harness_ancestry_pids) || return 1
  if fm_session_lock_trusted_session_id "$pids" >/dev/null \
    && fm_harness_pid_listed "$CLAUDE_PID" "$pids"; then
    printf '%s\n' "$CLAUDE_PID"
    return 0
  fi
  _fm_harness_outermost_pid "$pids"
}

# Keep the process birth time stable if a live harness changes its argv.
fm_session_lock_retirement_identity() (
  # The probe sources wake state only in this child. Lint the wake library separately.
  # shellcheck source=/dev/null
  . "${BASH_SOURCE[0]%/*}/fm-wake-lib.sh"
  identity=$(TZ=UTC fm_pid_identity "$1") || return 1
  case "$identity" in
    *' cmdline-hex='*) printf '%s\n' "${identity%% cmdline-hex=*}" ;;
    *) LC_ALL=C TZ=UTC ps -o lstart= -p "$1" ;;
  esac
)

# During a release the old lock can already be archived while a bound
# successor is still waiting to acquire it. A live, exact successor makes
# that interval unsafe for endpoint recovery.
fm_session_lock_live_successor() {  # <state>
  local state=$1 record successor marker identity
  for record in "$state"/.lock-retired.*; do
    [ -f "$record" ] && [ ! -L "$record" ] || continue
    { IFS= read -r _ && IFS= read -r successor && IFS= read -r marker && IFS= read -r identity; } < "$record" ||
      continue
    case "$marker" in "$state"/relay-start.*) ;; *) continue ;; esac
    [ -f "$marker" ] && [ ! -L "$marker" ] && [ "$(cat "$marker" 2>/dev/null)" = started ] || continue
    case "$successor" in ''|*[!0-9]*|0|1) continue ;; esac
    [ -n "$identity" ] && fm_harness_pid_alive "$successor" &&
      [ "$(fm_session_lock_retirement_identity "$successor")" = "$identity" ] && return 0
  done
  return 1
}

# Signal zero checks existence without signalling the process. Bash reports
# ESRCH explicitly in the C locale. Keep the targeted ps fallback for other
# diagnostics or platforms where Bash reports the error in a different form.
fm_session_lock_retired_pid_gone() {
  local pid=$1 probe rc=0
  case "$pid" in ''|0|*[!0-9]*) return 1 ;; esac
  if [ "$pid" -gt 0 ] 2>/dev/null && [ "$pid" -le 2147483647 ] 2>/dev/null; then
    probe=$(LC_ALL=C builtin kill -0 -- "$pid" 2>&1) && return 1
    case "$probe" in *"($pid) - No such process") return 0 ;; esac
  fi
  probe=$(LC_ALL=C ps -o pid= -p "$pid" 2>&1) || rc=$?
  [ "$rc" -eq 1 ] && [ -z "$probe" ]
}

fm_session_lock_retirement_identity_matches() {
  local record=$1 pid=$2 recorded live
  IFS= read -r recorded < "$record" || recorded=
  live=$(fm_session_lock_retirement_identity "$pid") || live=
  [ -z "$recorded" ] || [ -z "$live" ] || [ "$live" = "$recorded" ]
}

# A retirement record serves its outgoing session while that process lives and
# its successor while that one lives (handoff acknowledgement and release
# recovery read it through the successor). Once both are gone nothing reads it
# again, yet every hook and drain still visits it, so remove it.
fm_session_lock_retired_prune() {  # <state>
  local state=$1 file name pid successor
  for file in "$state"/.lock-retired.*; do
    [ -f "$file" ] && [ ! -L "$file" ] || continue
    name=${file##*/.lock-retired.}
    pid=${name%%.*}
    fm_session_lock_retired_pid_gone "$pid" || continue
    successor=
    { IFS= read -r _ && IFS= read -r successor; } < "$file" 2>/dev/null || :
    case "$successor" in ''|0|*[!0-9]*) continue ;; esac
    fm_session_lock_retired_pid_gone "$successor" || continue
    rm -f -- "$file"
  done
}

fm_session_lock_retired() {  # <state> [<ancestry-pids>] [<lock-pid>]
  local state=$1 pids=${2:-} owner=${3:-} file name pid thread
  for file in "$state"/.lock-retired.*; do
    [ -f "$file" ] || continue
    name=${file##*/.lock-retired.}
    pid=${name%%.*}
    if [ -n "$pids" ]; then
      fm_harness_pid_listed "$pid" "$pids" || continue
    elif fm_session_lock_retired_pid_gone "$pid"; then
      continue
    fi
    # Shared-runtime retirement belongs only to the authenticated old thread.
    if [ "$name" != "$pid" ]; then
      thread=$(sed -n '7p' "$file")
      [ -n "$thread" ] && [ "$thread" = "${CODEX_THREAD_ID:-}" ] || continue
    fi
    if [ -z "$pids" ]; then
      # Ignore a reused PID before taking the expensive ancestry snapshot.
      fm_session_lock_retirement_identity_matches "$file" "$pid" || continue
      pids=$(fm_harness_ancestry_pids) || return 1
      fm_harness_pid_listed "$pid" "$pids" || continue
    fi
    [ -n "$owner" ] || IFS= read -r owner < "$state/.lock" 2>/dev/null || true
    # The record is prepared before the atomic lock replacement. A failed
    # replacement leaves the outgoing owner active and able to retry.
    [ "$pid" != "$owner" ] || continue
    # The PID can have changed identity since the early check.
    fm_session_lock_retirement_identity_matches "$file" "$pid" || continue
    printf '%s\n' "$pid"
    return 0
  done
  return 1
}

# True when state dir $1 holds a session lock that this process's session owns:
# the recorded pid is ANY harness ancestor of the current process, or the lock
# was recorded by this same trusted Claude session and its recorded pid is still
# a live harness. Membership is the honest ancestry test, because the lock owner
# sits at an unknown depth in a contiguous Claude run - it is the outermost pid
# when the hook fires inside the session's own nested worker chain, and an inner
# pid when a harness-named daemon parents the session. The same-session path
# requires the recorded pid alive so that a dead one is reclaimed through
# bin/fm-lock.sh's ordinary stale-owner path, which refreshes line 1, rather than
# silently owned with a dead anchor. A missing lock, a malformed lock, a lock
# held by a harness outside this ancestry under another (or no) session id, or
# an ancestry that cannot be resolved all fail closed.
# A Codex primary started by bin/fm-codex-primary.sh runs under that launcher's
# Python process, which alone owns the session's private app-server and
# frontend. A relay transfers the lock to the successor pane's foreground
# process, that launcher, while the session's tools anchor on the innermost
# Codex process. On 10 Dec the remote host successor waited on its own launcher
# and retired the relay. The launcher counts as this session when it continues
# this session's contiguous harness run; acquisition then re-anchors the lock.
fm_session_lock_own_launcher() {  # <lock-pid>
  local args dir row pid comm seen=0 FM_HARNESS_NAME=
  args=$(fm_ps_args "$1") || return 1
  case "$args" in *python*' -B - '*) ;; *) return 1 ;; esac
  read -r _ _ _ dir _ <<< "$args"
  [ -f "$dir/fm-codex-primary.sh" ] || return 1
  while IFS= read -r row; do
    pid=${row%%$'\t'*}
    row=${row#*$'\t'}
    comm=${row%%$'\t'*}
    args=${row#*$'\t'}
    [ -n "$comm" ] || comm=$(fm_ps_comm "$pid") || return 1
    if [ "$pid" = "$1" ]; then
      [ "$seen" -eq 1 ]
      return
    fi
    if fm_harness_process_matches "$comm" "$args"; then
      seen=1
    elif [ "$seen" -eq 1 ]; then
      return 1
    fi
  done <<< "$(_fm_session_lock_chain)"
  return 1
}

# This process's ancestry as pid<TAB>comm<TAB>args lines, innermost first.
_fm_session_lock_chain() {
  local rows pid=$$ comm _
  rows=$(_fm_harness_ancestry_rows) || rows=
  if [ -n "$rows" ]; then
    printf '%s\n' "$rows"
    return 0
  fi
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
    comm=$(fm_ps_comm "$pid") || return 0
    printf '%s\t%s\t%s\n' "$pid" "$comm" "$(fm_ps_args "$pid")"
    pid=$(fm_ps_ppid "$pid")
    case "$pid" in '' | *[!0-9]* | 0) return 0 ;; esac
  done
}

fm_session_lock_owned_by_self() {  # <state> [expected lock pid]
  local state=$1 lock_pid pids
  lock_pid=''
  IFS= read -r -d '' lock_pid 2>/dev/null < "$state/.lock" || :
  lock_pid=${lock_pid%"${lock_pid##*[!$'\n']}"}
  fm_session_pid_valid "$lock_pid" || return 1
  [ "$#" -eq 1 ] || [ "$lock_pid" = "$2" ] || return 1
  pids=$(fm_harness_ancestry_pids) || return 1
  fm_session_lock_retired "$state" "$pids" "$lock_pid" >/dev/null && return 1
  fm_harness_pid_listed "$lock_pid" "$pids" && return 0
  fm_session_lock_own_launcher "$lock_pid" && return 0
  fm_session_lock_same_session "$state" "$pids" || return 1
  fm_harness_pid_alive "$lock_pid"
}

# True when state dir $1 records a live verified harness outside this process's
# contiguous harness ancestry that was not recorded by this same trusted Claude
# session. Sets FM_SESSION_LOCK_FOREIGN_OWNER_PID for a diagnostic caller.
# Malformed, missing, dead, and ancestry-uncertain locks are not foreign-owner
# evidence.
# shellcheck disable=SC2034 # Output global, read by the sourcing guard caller.
FM_SESSION_LOCK_FOREIGN_OWNER_PID=
fm_session_lock_foreign_owner_live() {
  local state=$1 lock_pid pids
  FM_SESSION_LOCK_FOREIGN_OWNER_PID=
  [ -f "$state/.lock" ] && [ ! -L "$state/.lock" ] || return 1
  lock_pid=''
  IFS= read -r -d '' lock_pid 2>/dev/null < "$state/.lock" || :
  lock_pid=${lock_pid%"${lock_pid##*[!$'\n']}"}
  fm_session_pid_valid "$lock_pid" || return 1
  pids=$(fm_harness_ancestry_pids) || return 1
  fm_harness_pid_listed "$lock_pid" "$pids" && return 1
  fm_harness_pid_alive "$lock_pid" || return 1
  fm_session_lock_own_launcher "$lock_pid" && return 1
  fm_session_lock_same_session "$state" "$pids" && return 1
  # shellcheck disable=SC2034 # Output global, read by the sourcing guard caller.
  FM_SESSION_LOCK_FOREIGN_OWNER_PID=$lock_pid
  return 0
}

# Read-only classification of state/.lock for machine-readable callers.
# Never acquires the lock. A held lock is not proof the holder is consuming
# wakes; that question belongs to the inbox readiness projection.
#
# Sets:
#   FM_LOCK_INSPECT_STATE         free|held|stale|unreadable|unknown
#   FM_LOCK_INSPECT_PID           recorded pid, or empty
#   FM_LOCK_INSPECT_LIVE_HARNESS  true|false|unknown
#   FM_HARNESS_NAME              verified holder's harness when held, or empty
#
# held: the recorded pid is a live verified harness.
# stale: the recorded pid is gone.
# unknown: the file or pid cannot be classified without guessing, including a
# live process that is not a verified harness. Existence of a lock file, a
# session record, or a pane is never treated as liveness.
# shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
FM_LOCK_INSPECT_STATE=unknown
FM_LOCK_INSPECT_PID=
FM_LOCK_INSPECT_LIVE_HARNESS=unknown
fm_session_lock_inspect() {  # <state>
  local state=$1 lock pid winpid win_rc
  FM_HARNESS_NAME=
  # shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
  FM_LOCK_INSPECT_STATE=unknown
  # shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
  FM_LOCK_INSPECT_PID=
  # shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
  FM_LOCK_INSPECT_LIVE_HARNESS=unknown
  lock="$state/.lock"
  if [ ! -e "$lock" ]; then
    FM_LOCK_INSPECT_STATE=free
    FM_LOCK_INSPECT_LIVE_HARNESS=false
    return 0
  fi
  if [ ! -f "$lock" ] || [ -L "$lock" ]; then
    FM_LOCK_INSPECT_STATE=unreadable
    return 0
  fi
  pid=$(cat "$lock" 2>/dev/null) || {
    FM_LOCK_INSPECT_STATE=unreadable
    return 0
  }
  pid=${pid%%$'\n'*}
  # shellcheck disable=SC2034 # Output global, read by lock status and inbox ready.
  FM_LOCK_INSPECT_PID=$pid
  fm_session_pid_valid "$pid" || return 0
  if winpid=$(fm_win_untag_pid "$pid"); then
    # The same verdicts as a local pid below, read from the Windows table.
    if fm_harness_pid_alive "$pid"; then
      FM_LOCK_INSPECT_STATE=held
      FM_LOCK_INSPECT_LIVE_HARNESS=true
      return 0
    fi
    win_rc=0
    fm_win_command "$winpid" >/dev/null || win_rc=$?
    case "$win_rc" in
      0) FM_LOCK_INSPECT_LIVE_HARNESS=false ;;
      1)
        FM_LOCK_INSPECT_STATE=stale
        FM_LOCK_INSPECT_LIVE_HARNESS=false
        ;;
    esac
    return 0
  fi
  if kill -0 "$pid" 2>/dev/null; then
    if fm_harness_pid_alive "$pid"; then
      FM_LOCK_INSPECT_STATE=held
      FM_LOCK_INSPECT_LIVE_HARNESS=true
    else
      FM_LOCK_INSPECT_STATE=unknown
      FM_LOCK_INSPECT_LIVE_HARNESS=false
    fi
    return 0
  fi
  if ps -o comm= -p "$pid" >/dev/null 2>&1; then
    FM_LOCK_INSPECT_STATE=unknown
    return 0
  fi
  # shellcheck disable=SC2034 # Output global, read by lock status and inbox ready.
  FM_LOCK_INSPECT_STATE=stale
  # shellcheck disable=SC2034 # Output global, read by lock status and inbox ready.
  FM_LOCK_INSPECT_LIVE_HARNESS=false
}
