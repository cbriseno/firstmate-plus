#!/usr/bin/env bash
# Worktree archive transactions for fm-control.sh and fm-worktree-archive.sh.
# archive_ref and archive_oid identify the immutable checkpoint. While
# archive_source_released=0, archive_source and archive_lease pin the old copy
# for return. worktree is cleared before return and republished after restore.

# shellcheck source=bin/fm-treehouse-reservations-lib.sh
. "$SCRIPT_DIR/fm-treehouse-reservations-lib.sh"

fm_archive_git() {
  python3 "$SCRIPT_DIR/fm-worktree-custody.py" "$@"
}

# A pending order still needs its original checkout. Handled receipts live
# in a subdirectory. An unverifiable inbox never authorizes a close.
fm_archive_inbox_clear() { # <task inbox directory>
  local message
  [ ! -L "$1" ] || return 1
  [ -e "$1" ] || return 0
  [ -d "$1" ] && [ -r "$1" ] && [ -x "$1" ] || return 1
  for message in "$1"/*.msg; do
    [ ! -e "$message" ] && [ ! -L "$message" ] || return 1
  done
  return 0
}

# Only done and failed jobs permit custody of an idle checkout. A long
# history used to start a new JSON reader for every entry under the lock.
# Recheck the inventory before returning and never cache an earlier pass.
fm_archive_jobs_settled() { # <task jobs directory>
  [ -e "$1" ] || [ -L "$1" ] || return 0
  python3 -IS - "$1" <<'PY'
import json
import os
from pathlib import Path
import stat
import sys

def identity(info):
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns

def snapshot(directory):
    before = directory.lstat()
    if not stat.S_ISDIR(before.st_mode):
        raise ValueError()
    files = {}
    for path in directory.iterdir():
        if path.name.endswith(".json"):
            info = path.lstat()
            if not stat.S_ISREG(info.st_mode):
                raise ValueError()
            files[path] = identity(info)
    return identity(before), files

def finished(directory):
    initial = snapshot(directory)
    for path, expected in initial[1].items():
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "rb") as stream:
            if identity(os.fstat(fd)) != expected:
                return False
            item = json.load(stream)
        if not isinstance(item, dict) or item.get("state") not in ("done", "failed"):
            return False
    return snapshot(directory) == initial

try:
    sys.exit(0 if finished(Path(sys.argv[1])) else 1)
except (OSError, ValueError, RecursionError):
    sys.exit(1)
PY
}

fm_archive_update_meta() { # <meta> <updated key=value>...
  python3 - "$@" <<'PY'
import os
from pathlib import Path
import sys
import tempfile

path = Path(sys.argv[1])
updates = [os.fsencode(entry) for entry in sys.argv[2:]]
keys = {entry.partition(b"=")[0] for entry in updates}
if path.is_symlink() or not path.is_file():
    sys.exit("worktree archive: unsafe task record")
old = [line for line in path.read_bytes().split(b"\n") if line and line.partition(b"=")[0] not in keys]
fd, replacement = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.archive-")
try:
    with os.fdopen(fd, "wb") as temp:
        temp.write(b"\n".join([*old, *updates, b""]))
        temp.flush()
        os.fchmod(temp.fileno(), path.stat().st_mode & 0o777)
        os.fsync(temp.fileno())
    os.replace(replacement, path)
    fd = os.open(path.parent, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)
finally:
    Path(replacement).unlink(missing_ok=True)
PY
}

fm_archive_pool() { # <project>
  (CDPATH='' cd -- "$1" && GIT_OPTIONAL_LOCKS=0 treehouse status --json)
}

fm_archive_slot() { # <inventory JSON> <copy path>
  jq -ce --arg path "$2" '
    [.[] | select(.path == $path)] |
    if length == 0 then {} elif length == 1 then .[0] else error("duplicate worktree slot") end
  ' <<< "$1"
}

fm_archive_slot_quiet() { # <slot JSON>
  jq -e '(.processes | type == "array" and length == 0)' >/dev/null <<< "$1"
}

fm_archive_no_other_record() { # <copy path> <own meta>
  local directory record value field
  # shellcheck disable=SC2153 # Both entry points supply STATE.
  fm_local_firstmate_state_dirs "$STATE" || return 1
  for directory in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
    [ ! -e "$directory" ] || { [ -d "$directory" ] && [ -r "$directory" ]; } || return 1
    for record in "$directory"/*.meta; do
      [ -e "$record" ] || [ -L "$record" ] || continue
      [ -f "$record" ] && [ ! -L "$record" ] && [ -r "$record" ] || return 1
      [ ! "$record" -ef "$2" ] || continue
      for field in worktree home archive_restore_worktree; do
        fm_meta_get "$record" "$field" value
        [ -z "$value" ] || [ ! "$value" -ef "$1" ] || return 1
      done
      if [ "$(fm_meta_get "$record" archive_source_released)" = 0 ]; then
        fm_meta_get "$record" archive_source value
        [ -z "$value" ] || [ ! "$value" -ef "$1" ] || return 1
      fi
    done
  done
}

fm_archive_ref_prefix() { # <task>
  local home key
  home=$(CDPATH='' cd -- "$FM_HOME" && pwd -P) || return 1
  key=$(printf '%s' "$home" | git hash-object --stdin) || return 1
  printf 'refs/firstmate/archive/%s/%s\n' "$key" "$1"
}

fm_archive_checkpoint() { # <worktree> <ref prefix> -> <ref> <oid>
  local ref oid
  ref="$2/$(date -u +%Y%m%dT%H%M%SZ)-${BASHPID:-$$}-$RANDOM"
  oid=$(fm_archive_git archive "$1" "$ref") || return 1
  [ "$(git -C "$1" rev-parse --verify "$ref")" = "$oid" ] || return 1
  fm_archive_git verify "$1" "$oid" || return 1
  printf '%s %s\n' "$ref" "$oid"
}

fm_archive_read_checkpoint() { # <meta> <project> -> FM_ARCHIVE_REF and FM_ARCHIVE_OID
  local task prefix generation
  task=${1##*/}; task=${task%.meta}
  prefix=$(fm_archive_ref_prefix "$task") || return 1
  FM_ARCHIVE_REF=$(fm_meta_get "$1" archive_ref)
  FM_ARCHIVE_OID=$(fm_meta_get "$1" archive_oid)
  generation=$(fm_meta_get "$1" archive_gen)
  case "$FM_ARCHIVE_REF" in "$prefix"/*) ;; *) return 1 ;; esac
  [[ "$FM_ARCHIVE_OID" =~ ^([a-f0-9]{40}|[a-f0-9]{64})$ ]] &&
    [ -n "$generation" ] && [ "$generation" = "$(fm_meta_get "$1" spawn_gen)" ] &&
    [ "$(git -C "$2" rev-parse --verify "$FM_ARCHIVE_REF^{commit}" 2>/dev/null)" = "$FM_ARCHIVE_OID" ]
}

fm_archive_return_source() { # <meta> <project> <task>, with project and meta locks
  local meta=$1 project=$2 task=$3 source lease inventory slot actual return_oid recovery_ref recovery
  [ "$(fm_meta_get "$meta" archive_source_released)" != 1 ] || return 0
  fm_archive_read_checkpoint "$meta" "$project" || return 1
  source=$(fm_meta_get "$meta" archive_source)
  lease=$(fm_meta_get "$meta" archive_lease)
  [ -n "$source" ] && [ -n "$lease" ] || return 1
  inventory=$(fm_archive_pool "$project") || return 1
  slot=$(fm_archive_slot "$inventory" "$source") || return 1
  actual=$(jq -r '.lease_id // ""' <<< "$slot")
  if [ "$lease" = "$actual" ]; then
    [ "$(jq -r '.lease_holder // ""' <<< "$slot")" = "firstmate:$task" ] || return 1
    fm_treehouse_pool_slot "$project" "$source" && fm_archive_slot_quiet "$slot" || return 1
    fm_treehouse_slot_owner_state "$source" "$task"
    [ "$FM_TREEHOUSE_SLOT_OWNER" = mine ] || return 1
    return_oid=$FM_ARCHIVE_OID
    if [ "$(fm_meta_get "$meta" archive_return_started)" = 1 ]; then
      # A partial reset can remove original edits. Keep that checkpoint as
      # the resume source and preserve any later edits in a separate ref.
      if ! fm_archive_git return-progress "$source" "$FM_ARCHIVE_OID"; then
        recovery_ref=$(fm_meta_get "$meta" archive_return_recovery_ref)
        if ! { [[ "$recovery_ref" == "${FM_ARCHIVE_REF%/*}/interrupted-return/"* ]] &&
               return_oid=$(git -C "$source" rev-parse --verify "$recovery_ref^{commit}" 2>/dev/null) &&
               fm_archive_git verify "$source" "$return_oid"; }; then
          recovery=$(fm_archive_checkpoint "$source" "${FM_ARCHIVE_REF%/*}/interrupted-return") || return 1
          recovery_ref=${recovery%% *}
          return_oid=${recovery#* }
          fm_archive_update_meta "$meta" "archive_return_recovery_ref=$recovery_ref" || return 1
        fi
        printf 'Retained interrupted return of %s in %s\n' "$task" "$recovery_ref" >&2
      fi
    elif ! fm_archive_git verify "$source" "$FM_ARCHIVE_OID"; then
      fm_archive_update_meta "$meta" "worktree=$source" archive_ref= archive_source_released= || return 1
      return 1
    fi
    inventory=$(fm_archive_pool "$project") || return 1
    slot=$(fm_archive_slot "$inventory" "$source") || return 1
    jq -e --arg lease "$lease" --arg holder "firstmate:$task" \
      '.lease_id == $lease and .lease_holder == $holder' >/dev/null <<< "$slot" || return 1
    fm_archive_slot_quiet "$slot" || return 1
    python3 "$SCRIPT_DIR/fm-worker-processes.py" archive-gone "$meta" || return 1
    fm_archive_update_meta "$meta" archive_return_started=1 || return 1
    # A return can reset its checkout. Detaching preserves the shared branch
    # independently of how Treehouse cleans the leased copy.
    fm_archive_git detach "$source" "$return_oid" || return 1
    (CDPATH='' cd -- "$project" && treehouse return --force --if-lease-id "$lease" "$source") >&2 || return 1
    inventory=$(fm_archive_pool "$project") || return 1
    slot=$(fm_archive_slot "$inventory" "$source") || return 1
    actual=$(jq -r '.lease_id // ""' <<< "$slot")
    [ "$actual" != "$lease" ] || return 1
  fi
  if [ -z "$actual" ] && [ -d "$source" ] && fm_archive_slot_quiet "$slot" &&
     jq -e '.status == "available"' >/dev/null <<< "$slot"; then
    fm_treehouse_slot_owner_release "$source" "$task" || return 1
  fi
  fm_archive_update_meta "$meta" archive_source_released=1
}

fm_archive_restore_worktree() ( # <meta> <task> <harness> <model> <effort>, with project and control locks
  local meta=$1 task=$2 project meta_lock
  local inventory slot path lease holder receipt prefix fallback names current actual
  project=$(fm_meta_get "$meta" project)
  meta_lock=$(fm_meta_lock_path "$meta") || return 1
  fm_lock_try_acquire "$meta_lock" || return 76
  trap 'fm_lock_release "$meta_lock"' EXIT
  [ -z "$(fm_meta_get "$meta" worktree)" ] || return 1
  fm_archive_read_checkpoint "$meta" "$project" || return 1
  fm_archive_update_meta "$meta" "archive_resume_harness=$3" "archive_resume_model=$4" "archive_resume_effort=$5" \
    "archive_resume_queue_owner=${FM_ARCHIVE_RESUME_QUEUE_OWNER:-control}" || return 1
  fm_archive_return_source "$meta" "$project" "$task" || {
    printf 'deferred: the archived copy for %s still has a return in progress\n' "$task" >&2
    return 76
  }
  holder="firstmate:$task"
  path=$(fm_meta_get "$meta" archive_restore_worktree)
  lease=$(fm_meta_get "$meta" archive_restore_lease)
  inventory=$(fm_archive_pool "$project") || return 1
  if [ -z "$path" ]; then
    # The durable intent precedes get, so a process killed before recording the
    # returned path can find its unclaimed lease by holder on retry.
    names=$(jq -ce --arg holder "$holder" '[.[] | select(.lease_holder == $holder)]' <<< "$inventory") || return 1
    case "$(jq -r length <<< "$names")" in
      0)
        fm_treehouse_reserve_existing_slots "$project" "$STATE" || return 1
        fm_archive_update_meta "$meta" archive_restore_intent=1 || return 1
        if ! receipt=$(CDPATH='' cd -- "$project" && treehouse get --lease --json --no-fetch --lease-holder "$holder" 2>&1); then
          case "$receipt" in
            *'worktrees are in use'*)
              fm_archive_update_meta "$meta" archive_restore_intent= || return 1
              printf 'deferred: Treehouse pool for %s is full; no copy is available to restore %s\n' "$project" "$task" >&2
              return 75 ;;
            *) printf '%s\n' "$receipt" >&2; return 1 ;;
          esac
        fi
        slot=$(printf '%s\n' "$receipt" | jq -ceR 'fromjson? | objects') || return 1
        ;;
      1)
        [ "$(fm_meta_get "$meta" archive_restore_intent)" = 1 ] || return 1
        slot=$(jq -ce '.[0]' <<< "$names") || return 1
        ;;
      *) return 1 ;;
    esac
    path=$(jq -er '.path' <<< "$slot") || return 1
    lease=$(jq -er '.lease_id' <<< "$slot") || return 1
    fm_treehouse_pool_slot "$project" "$path" && fm_archive_no_other_record "$path" "$meta" || return 1
    fm_treehouse_slot_owner_state "$path" "$task"
    case "$FM_TREEHOUSE_SLOT_OWNER" in absent|mine) ;; *) return 1 ;; esac
    fm_archive_update_meta "$meta" "archive_restore_worktree=$path" "archive_restore_lease=$lease" || return 1
  fi
  inventory=$(fm_archive_pool "$project") || return 1
  slot=$(fm_archive_slot "$inventory" "$path") || return 1
  actual=$(jq -r '.lease_id // ""' <<< "$slot")
  if [ "$actual" != "$lease" ]; then
    # A completed return can be followed by a crashed metadata update. Never
    # touch the old path unless the exact lease is still present.
    fm_archive_update_meta "$meta" archive_restore_worktree= archive_restore_lease= archive_restore_intent= archive_restore_started= || return 1
    printf 'deferred: the previous replacement lease ended; retry restore for %s\n' "$task" >&2
    return 76
  fi
  jq -e --arg lease "$lease" --arg holder "$holder" '.lease_id == $lease and .lease_holder == $holder' >/dev/null <<< "$slot" ||
    return 1
  fm_treehouse_pool_slot "$project" "$path" && fm_archive_slot_quiet "$slot" || return 1
  fm_treehouse_slot_owner_state "$path" "$task"
  case "$FM_TREEHOUSE_SLOT_OWNER" in absent|mine) ;; *) return 1 ;; esac
  fm_treehouse_slot_owner_claim "$path" "$task" "$FM_HOME" || return 1
  fm_archive_git recover-index-lock "$path" "$FM_ARCHIVE_OID" || return 1
  current=$(git -C "$path" status --porcelain --untracked-files=all) || return 1
  if [ -n "$current" ] || [ "$(fm_meta_get "$meta" archive_restore_started)" = 1 ]; then
    # The previous restore had no worker yet, but still save what it left.
    # Only return the exact replacement lease recorded by that attempt.
    prefix=$(fm_archive_ref_prefix "$task") || return 1
    fallback=$(fm_archive_checkpoint "$path" "$prefix/interrupted-restore") || return 1
    printf 'Retained partial restore of %s in %s\n' "$task" "${fallback%% *}" >&2
    fm_archive_git detach "$path" "${fallback#* }" || return 1
    (CDPATH='' cd -- "$project" && treehouse return --force --if-lease-id "$lease" "$path") >&2 || return 1
    fm_treehouse_slot_owner_release "$path" "$task" || return 1
    fm_archive_update_meta "$meta" archive_restore_worktree= archive_restore_lease= archive_restore_intent= archive_restore_started= || return 1
    printf 'deferred: returned the interrupted replacement copy for %s; retry its restore\n' "$task" >&2
    return 76
  fi
  fm_archive_update_meta "$meta" archive_restore_started=1 || return 1
  fm_archive_git restore "$path" "$FM_ARCHIVE_OID" >&2 || return 1
  fm_archive_update_meta "$meta" "worktree=$path" archive_restore_intent= archive_restore_worktree= archive_restore_lease= archive_restore_started= || return 1
  printf '%s\n' "$path"
)
