#!/usr/bin/env bash
# A Treehouse checkout remains reserved after its worker stops. Callers hold
# the native project lock while adopting older records and leasing a slot.
# A bulk pass reads the pool once and updates its inventory as it leases.
# Requires the wake, backend and secondmate-registry libraries.
# shellcheck disable=SC2034 # Callers read FM_TREEHOUSE_CREATED_LEASE.

fm_treehouse_reserve_slot() { # <project> <worktree> <task-id>
  local project=$1 worktree=$2 owner=$3 listing slot lease holder result
  FM_TREEHOUSE_CREATED_LEASE=0
  if [ -z "${FM_TREEHOUSE_RESERVATION_TOOLS:-}" ]; then
    if ! treehouse lease --help 2>&1 | grep -q -- '--lease-holder' ||
       ! treehouse status --help 2>&1 | grep -q -- '--json'; then
      echo 'error: Treehouse must support lease and status --json to protect task copies; update Treehouse before spawning' >&2
      return 1
    fi
    FM_TREEHOUSE_RESERVATION_TOOLS=1
  fi
  listing=${FM_TREEHOUSE_RESERVATION_INVENTORY:-}
  if [ -z "$listing" ]; then
    listing=$(CDPATH='' cd -- "$project" && GIT_OPTIONAL_LOCKS=0 treehouse status --json) || return 1
    [ "${FM_TREEHOUSE_RESERVATION_BULK:-0}" != 1 ] || FM_TREEHOUSE_RESERVATION_INVENTORY=$listing
  fi
  slot=$(printf '%s' "$listing" | jq -er --arg path "$worktree" \
    '[.[] | select(.path == $path)] | if length == 1 then .[0].name else error("slot not found") end') || return 1
  lease=$(printf '%s' "$listing" | jq -er --arg path "$worktree" \
    '.[] | select(.path == $path) | .lease_id // ""') || lease=
  holder=$(printf '%s' "$listing" | jq -er --arg path "$worktree" \
    '.[] | select(.path == $path) | .lease_holder // ""') || holder=
  if [ -n "$lease" ]; then
    [ "$holder" = "firstmate:$owner" ] || {
      echo "error: Treehouse slot $worktree is already reserved by another holder; refusing to change it" >&2
      return 1
    }
    return 0
  fi
  result=$(CDPATH='' cd -- "$project" && treehouse lease "$slot" --lease-holder "firstmate:$owner") || return 1
  FM_TREEHOUSE_CREATED_LEASE=1
  [ "$result" = "$worktree" ] || {
    echo "error: Treehouse reserved an unexpected slot for $owner; refusing to continue" >&2
    return 1
  }
  [ -z "${FM_TREEHOUSE_RESERVATION_INVENTORY:-}" ] || FM_TREEHOUSE_RESERVATION_INVENTORY=$(printf '%s' "$listing" | jq -c --arg path "$worktree" --arg holder "firstmate:$owner" \
    'map(if .path == $path then .lease_id = (if (.lease_id // "") == "" then "reserved" else .lease_id end) | .lease_holder = $holder else . end)') || FM_TREEHOUSE_RESERVATION_INVENTORY=
}

fm_treehouse_reserve_existing_slots() { # <project> <state-directory>
  local project=$1 own_state=$2
  local FM_TREEHOUSE_RESERVATION_BULK=1 FM_TREEHOUSE_RESERVATION_INVENTORY=
  local state meta id worktree other_state other field other_worktree owner_home
  fm_local_firstmate_state_dirs "$own_state" || {
    echo "error: cannot inspect existing task copies: $FM_LOCAL_FIRSTMATE_ERROR" >&2
    return 1
  }
  for state in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
    if [ -e "$state" ] && { [ ! -d "$state" ] || [ ! -r "$state" ] || [ ! -x "$state" ]; }; then
      echo "error: cannot read task records in $state" >&2
      return 1
    fi
    for meta in "$state"/*.meta; do
      [ -e "$meta" ] || [ -L "$meta" ] || continue
      [ -f "$meta" ] && [ ! -L "$meta" ] && [ -r "$meta" ] || {
        echo "error: cannot safely read task record $meta" >&2
        return 1
      }
      case "$(fm_meta_get "$meta" kind)" in secondmate|host) continue ;; esac
      id=${meta##*/}; id=${id%.meta}
      worktree=$(fm_meta_get "$meta" worktree)
      if [ -z "$worktree" ] || ! fm_treehouse_pool_slot "$project" "$worktree"; then
        continue
      fi
      worktree=$(CDPATH='' cd -- "$worktree" && pwd -P) || return 1
      owner_home=${state%/state}
      [ "$state" != "$own_state" ] && [ ! "$state" -ef "$own_state" ] || owner_home=$FM_HOME
      fm_treehouse_slot_owner_state "$worktree" "$id" "$owner_home"
      case "$FM_TREEHOUSE_SLOT_OWNER" in
        other) continue ;; # A newer owner already holds this stale record's copy.
        unsafe) echo "error: cannot prove the owner and home of $worktree" >&2; return 1 ;;
        absent)
          for other_state in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
            for other in "$other_state"/*.meta; do
              [ -e "$other" ] || [ -L "$other" ] || continue
              [ -f "$other" ] && [ ! -L "$other" ] && [ -r "$other" ] || return 1
              [ "$other" != "$meta" ] || continue
              for field in worktree home archive_restore_worktree; do
                other_worktree=$(fm_meta_get "$other" "$field")
                [ -d "$other_worktree" ] || continue
                other_worktree=$(CDPATH='' cd -- "$other_worktree" && pwd -P) || return 1
                [ "$other_worktree" != "$worktree" ] || {
                  echo "error: multiple tasks name unclaimed Treehouse slot $worktree; reconcile its owner before spawning" >&2
                  return 1
                }
              done
            done
          done ;;
      esac
      fm_treehouse_reserve_slot "$project" "$worktree" "$id" || return 1
    done
  done
}
