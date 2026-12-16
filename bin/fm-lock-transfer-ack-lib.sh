#!/usr/bin/env bash
# Line 5 of the retirement record reflects the successor's native wake drain.
# Only the drain and ack paths write it, while holding the wake queue lock.

fm_transfer_release_directory() {  # <state> <start-file>
  case "$2" in "$1"/relay-start.*) ;; *) return 1 ;; esac
  printf '%s/.lock-release.%s\n' "$1" "${2##*/}"
}

fm_transfer_ack_complete() {  # <proof>
  case "$1" in acknowledged|empty) return 0 ;; esac
  return 1
}

# Under the queue lock. A completed proof stays valid after another relay
# changes the lock owner. Incomplete or unsafe records cannot prove that an
# acknowledgement no longer owns removals from the queue.
fm_transfer_ack_all_complete() {  # <state>
  local file outgoing successor start identity proof
  for file in "$1"/.lock-retired.*; do
    [ -e "$file" ] || [ -L "$file" ] || continue
    [ -f "$file" ] && [ ! -L "$file" ] || return 1
    {
      IFS= read -r outgoing && IFS= read -r successor && IFS= read -r start &&
      IFS= read -r identity && IFS= read -r proof
    } 2>/dev/null < "$file" || return 1
    [ -n "$outgoing" ] && [ -n "$start" ] && [ -n "$identity" ] || return 1
    case "$successor" in ''|*[!0-9]*|0|1) return 1 ;; esac
    fm_transfer_ack_complete "$proof" || return 1
  done
}

fm_transfer_ack_record() {  # <state> <successor-pid> [<start-file> [<release-receipt>]]
  local state=$1 successor=$2 start=${3:-} live file pid mark identity proof receipt
  FM_TRANSFER_ACK_FILE='' FM_TRANSFER_ACK_PROOF='' FM_TRANSFER_ACK_RECEIPT=''
  [ "$(cat "$state/.lock" 2>/dev/null)" = "$successor" ] || return 1
  fm_harness_pid_alive "$successor" || return 1
  live=$(fm_session_lock_retirement_identity "$successor") || return 1
  [ -n "$live" ] || return 1
  for file in "$state"/.lock-retired.*; do
    [ -f "$file" ] && [ ! -L "$file" ] || continue
    {
      read -r _
      read -r pid
      IFS= read -r mark
      IFS= read -r identity
      IFS= read -r proof || true
      IFS= read -r receipt || true
    } < "$file"
    [ "$pid" = "$successor" ] && [ "$identity" = "$live" ] || continue
    [ -z "$start" ] || [ "$mark" = "$start" ] || continue
    [ "$#" -lt 4 ] || [ "$receipt" = "$4" ] || continue
    [ -z "$FM_TRANSFER_ACK_FILE" ] || return 1
    FM_TRANSFER_ACK_FILE=$file FM_TRANSFER_ACK_PROOF=$proof
    # The transfer-ack command reads this output from the sourced library.
    # shellcheck disable=SC2034
    FM_TRANSFER_ACK_RECEIPT=$receipt
  done
  [ -n "$FM_TRANSFER_ACK_FILE" ] && [ "$(cat "$state/.lock" 2>/dev/null)" = "$successor" ]
}

# Record only a successful native Stop of the exact transferred owner.
# Neither a launcher, an idle probe nor a SessionStart event can stand in
# for this boundary. Keep one receipt per home, qualified by the attempt.
fm_transfer_stop_matches() {  # <state> <successor pid> <process identity> <marker>
  local state=$1 pid=$2 identity=$3 marker=$4 receipt
  receipt="$state/.relay-first-stop"
  [ -n "$identity" ] && [ -f "$receipt" ] && [ ! -L "$receipt" ] &&
    [ "$marker" = "$state/${marker##*/}" ] &&
    [ "$(cat "$receipt" 2>/dev/null)" = "$pid"$'\t'"${marker##*/}"$'\t'"$identity" ] &&
    [ "$(cat "$state/.lock" 2>/dev/null)" = "$pid" ] &&
    [ "$(cat "$state/.session-start-complete" 2>/dev/null)" = "$pid" ]
}

fm_transfer_record_stop() (  # <state> <verified successor pid> <process identity>
  local state=$1 owner=$2 identity=$3 marker=''
  [ "$(cat "$state/.session-start-complete" 2>/dev/null)" = "$owner" ] || return 1
  [ "$(fm_pid_identity "$owner")" = "$identity" ] || return 1
  fm_transfer_ack_record "$state" "$owner" || return 1
  marker=$(sed -n '3p' "$FM_TRANSFER_ACK_FILE") || return 1
  case "$marker" in "$state"/relay-start.*) ;; *) return 1 ;; esac
  [ "${marker%/*}" = "$state" ] && [ -f "$marker" ] && [ ! -L "$marker" ] &&
    [ "$(cat "$marker")" = started ] || return 1
  fm_transfer_stop_matches "$state" "$owner" "$identity" "$marker" && return 0
  [ ! -e "$state/.relay-first-stop" ] || [ -f "$state/.relay-first-stop" ] || return 1
  [ ! -L "$state/.relay-first-stop" ] && [ "$(cat "$state/.lock")" = "$owner" ] || return 1
  fm_primary_wake_record "$state/.relay-first-stop" "$owner" "${marker##*/}" "$identity"
)

fm_transfer_ack_write() {  # <proof>
  local tmp
  tmp=$(mktemp "${FM_TRANSFER_ACK_FILE%/*}/.lock-ack.XXXXXX") || return 1
  if head -n 4 "$FM_TRANSFER_ACK_FILE" > "$tmp" &&
    printf '%s\n' "$1" >> "$tmp" &&
    tail -n +6 "$FM_TRANSFER_ACK_FILE" >> "$tmp" &&
    mv -f -- "$tmp" "$FM_TRANSFER_ACK_FILE"; then
    FM_TRANSFER_ACK_PROOF=$1
    return 0
  fi
  rm -f -- "$tmp"
  return 1
}

fm_transfer_ack_drain() {  # <actor-view>: empty file or exact presented wake rows
  local rows
  [ -z "$FM_TRANSFER_ACK_PROOF" ] || return 0
  rows=$(awk -F '\t' 'NF >= 5 {printf "%s ", $2}' "$1") || return 1
  if [ -n "$rows" ]; then
    fm_transfer_ack_write "pending ${rows% }"
  else
    fm_transfer_ack_write empty
  fi
}

fm_transfer_ack_queue_identity() {  # <queue> [<before snapshot> <after snapshot>]
  python3 - "$@" <<'PY'
import hashlib
import os
import sys


def identity(stat):
    return f"{stat.st_dev}:{stat.st_ino}:{stat.st_size}:{stat.st_mtime_ns}"


def prefix_digest(queue, size):
    checksum = hashlib.sha256()
    last = b""
    while size:
        block = queue.read(min(size, 65536))
        if not block:
            raise ValueError("queue prefix is incomplete")
        checksum.update(block)
        last = block[-1:]
        size -= len(block)
    return checksum.hexdigest(), last


def match(queue, stat, recorded):
    fields = recorded.split(":")
    if len(fields) == 4:
        # An old prepared record has no byte evidence for an append.
        return recorded == identity(stat)
    if len(fields) != 5 or fields[:2] != [str(stat.st_dev), str(stat.st_ino)]:
        return False
    size = int(fields[2])
    if not 0 <= size <= stat.st_size:
        return False
    digest, last = prefix_digest(queue, size)
    if digest != fields[4]:
        return False
    if size < stat.st_size:
        if size and last != b"\n":
            return False
        queue.seek(-1, os.SEEK_END)
        return queue.read(1) == b"\n"
    return True


path, *snapshots = sys.argv[1:]
try:
    with open(path, "rb") as queue:
        stat = os.fstat(queue.fileno())
        original = identity(stat)
        if not snapshots:
            digest, _ = prefix_digest(queue, stat.st_size)
            result = f"{original}:{digest}"
        else:
            result = ""
            for side, snapshot in zip(("before", "after"), snapshots):
                queue.seek(0)
                if match(queue, stat, snapshot):
                    result = side
                    break
        if not result or identity(os.stat(path)) != original:
            sys.exit(1)
        print(result)
except (OSError, ValueError):
    sys.exit(1)
PY
}

fm_transfer_ack_stage() {  # <removed rows> <current queue> <replacement queue>
  local remaining next before after
  case "$FM_TRANSFER_ACK_PROOF" in pending\ *) ;; *) return 0 ;; esac
  [ -n "$1" ] || return 0
  remaining=$(awk -v owed="${FM_TRANSFER_ACK_PROOF#pending }" '
    BEGIN { n=split(owed, sequences, " ") }
    { sub(/^[0-9]+-/, "", $1); removed[$1]=1 }
    END { for (i=1; i<=n; i++) if (!(sequences[i] in removed)) printf "%s ", sequences[i] }
  ' <<< "$1") || return 1
  next=acknowledged
  if [ -n "$remaining" ]; then
    next="pending ${remaining% }"
  fi
  [ "$next" != "$FM_TRANSFER_ACK_PROOF" ] || return 0
  before=$(fm_transfer_ack_queue_identity "$2") || return 1
  after=$(fm_transfer_ack_queue_identity "$3") || return 1
  fm_transfer_ack_write "staged|$before|$after|$FM_TRANSFER_ACK_PROOF|$next"
}

fm_transfer_ack_recover() {  # <current queue, under the queue lock>
  local before after previous next current
  FM_TRANSFER_ACK_RECOVERED_FROM='' FM_TRANSFER_ACK_RECOVERED_TO=''
  case "$FM_TRANSFER_ACK_PROOF" in staged\|*) ;; *) return 0 ;; esac
  IFS='|' read -r _ before after previous next <<< "$FM_TRANSFER_ACK_PROOF"
  current=$(fm_transfer_ack_queue_identity "$1" "$before" "$after" 2>/dev/null) || return 0
  # A native append keeps the recorded prefix. A replacement file or edited
  # prefix cannot prove this acknowledgement, even if it has the same rows.
  case "$current" in
    before) fm_transfer_ack_write "$previous" ;;
    after)
      fm_transfer_ack_write "$next" || return 1
      FM_TRANSFER_ACK_RECOVERED_FROM=$previous
      FM_TRANSFER_ACK_RECOVERED_TO=$next
      ;;
  esac
}

# A pending row that left the queue by another path is no longer owed. A drain
# retires rows no actor could consume before it applies an acknowledgement,
# so a retired row never reached fm_transfer_ack_stage: on 9 Dec the remote host
# successor acknowledged row 1531 in the same call that retired it, the proof
# kept "pending 1531" and the outgoing primary's pane stayed open.
fm_transfer_ack_settle() {  # <current queue, under the queue lock>
  local remaining next
  local queue=$1
  case "$FM_TRANSFER_ACK_PROOF" in pending\ *) ;; *) return 0 ;; esac
  [ -e "$queue" ] || queue=/dev/null
  remaining=$(awk -F '\t' -v owed="${FM_TRANSFER_ACK_PROOF#pending }" '
    BEGIN { n=split(owed, sequences, " ") }
    NF >= 5 { queued[$2]=1 }
    END { for (i=1; i<=n; i++) if (sequences[i] in queued) printf "%s ", sequences[i] }
  ' "$queue") || return 1
  next=acknowledged
  [ -z "$remaining" ] || next="pending ${remaining% }"
  [ "$next" = "$FM_TRANSFER_ACK_PROOF" ] || fm_transfer_ack_write "$next"
}

fm_transfer_ack_recovered_row() {  # <sequence>
  case " ${FM_TRANSFER_ACK_RECOVERED_FROM#pending } " in
    *" $1 "*) ;;
    *) return 1 ;;
  esac
  case " ${FM_TRANSFER_ACK_RECOVERED_TO#pending } " in
    *" $1 "*) return 1 ;;
  esac
  return 0
}
