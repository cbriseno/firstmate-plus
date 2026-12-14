#!/usr/bin/env bash
# Voluntary handoff, initiated by the live outgoing primary.
# Check the launcher's ancestry before opening a pane. A real transfer
# checks again under the claim with the start file and waiting successor PID.
# The caller must have finished its fleet work. This command closes no pane.
set -eu

script_dir=${BASH_SOURCE[0]%/*}
usage='usage: fm-lock.sh transfer --check-owner | START_FILE SUCCESSOR_PID'
case "${1:-}" in
  --help|-h) echo "$usage"; exit 0 ;;
  --check-owner) [ "$#" -eq 1 ] || { echo "$usage" >&2; exit 2; } ;;
  *)
    [ "$#" -eq 2 ] || { echo "$usage" >&2; exit 2; }
    start=$1 successor=$2
    case "$successor" in ''|*[!0-9]*|0|1) exit 2 ;; esac ;;
esac
FM_HOME=${FM_HOME:-${FM_ROOT_OVERRIDE:-$(dirname "$script_dir")}}
export FM_HOME
# shellcheck source=bin/fm-session-lock-lib.sh
. "$script_dir/fm-session-lock-lib.sh"
refuse() { printf 'lock transfer: %s\n' "$*" >&2; exit 1; }

read_transfer_caller() {
  local ancestry
  ancestry=$(fm_harness_ancestry_pids) || refuse 'outgoing harness ancestry is unavailable'
  retired_owner=$(fm_session_lock_retired "$STATE" "$ancestry") || retired_owner=
  [ -z "$retired_owner" ] || return 0
  fm_session_lock_inspect "$STATE"
  owner=$FM_LOCK_INSPECT_PID
  if [ "$FM_LOCK_INSPECT_STATE" != held ] || [ "$(cat "$STATE/.lock")" != "$owner" ] ||
    ! fm_harness_pid_listed "$owner" "$ancestry"; then
    refuse 'the caller must be inside the live outgoing lock owner'
  fi
}

# A probe does not acquire a claim, create the state directory or prepare
# a transfer. Retired callers may replay a transfer but cannot start one.
if [ "$1" = --check-owner ]; then
  STATE=${FM_STATE_OVERRIDE:-${STATE:-$FM_HOME/state}}
  read_transfer_caller
  [ -z "$retired_owner" ] || refuse 'outgoing session already transferred'
  exit 0
fi

# shellcheck source=bin/fm-wake-lib.sh
. "$script_dir/fm-wake-lib.sh"
# shellcheck source=bin/fm-lock-transfer-ack-lib.sh
. "$script_dir/fm-lock-transfer-ack-lib.sh"

claim="$STATE/.lock.acquire"
fm_lock_acquire_wait_max "$claim" 5 || refuse 'session-lock claim is busy; retry the same successor'
queue_held=0 tmp='' sidecar='' owner=''
cleanup() {
  [ -z "$tmp" ] || rm -f -- "$tmp"
  if [ -n "$sidecar" ]; then
    # Restore the old trusted id only if the atomic switch did not commit.
    if [ "$(cat "$STATE/.lock" 2>/dev/null)" = "$owner" ]; then
      mv -f -- "$sidecar" "$STATE/.lock-session" || echo 'lock transfer: could not restore the old session sidecar' >&2
    else
      rm -f -- "$sidecar"
    fi
  fi
  [ "$queue_held" -eq 0 ] || fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  fm_lock_release "$claim"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

case "$start" in
  "$FM_HOME"/state/relay-start.*) ;;
  *) refuse 'use the existing relay start file in this home' ;;
esac
release_dir=$(fm_transfer_release_directory "$STATE" "$start") || release_dir=
lock_wake_queue() {
  # Serialize with acknowledgement writes without changing the queue.
  fm_lock_acquire_wait_max "$FM_WAKE_QUEUE_LOCK" 5 || refuse 'wake queue is busy; retry the same successor'
  queue_held=1
}
native_release() {
  [ -n "$release_dir" ] || refuse 'native transfer requires the registered home state directory'
  lock_wake_queue
  printf '%s\0' "$FM_HOME" "$STATE" "context relay" "$release_dir" \
    "$STATE/.codex-native-binding.json" "$start" "$successor" \
    | python3 -B "$script_dir/fm-lock-release.py" relay-transfer
}

if [ -n "$release_dir" ] && { [ -e "$release_dir" ] || [ -L "$release_dir" ]; }; then
  native_release
  exit 0
fi
read_transfer_caller
if [ -n "$retired_owner" ]; then
  { read -r _; read -r previous; read -r marker; IFS= read -r recorded_next; } < "$STATE/.lock-retired.$retired_owner"
  [ "$previous" = "$successor" ] && [ "$marker" = "$start" ] ||
    refuse 'outgoing session already transferred to another attempt'
  [ "$(cat "$STATE/.lock")" = "$successor" ] &&
    [ "$(fm_session_lock_retirement_identity "$successor")" = "$recorded_next" ] ||
    refuse 'the transferred successor is no longer the live lock owner'
  echo "lock already transferred: harness pid $successor"
  exit 0
fi

[ -f "$start" ] && [ ! -L "$start" ] && [ "$(cat "$start")" = started ] ||
  refuse 'the official relay command has not marked this attempt started'
if [ "$owner" = "$successor" ] || ! fm_harness_pid_alive "$successor"; then
  refuse 'a different live successor harness is required'
fi
command_line=$(fm_ps_args "$owner") || refuse 'outgoing harness command is unavailable'
case "$command_line" in
  *' app-server'|*' app-server '*)
    native_release
    exit 0 ;;
esac
command_line=$(fm_ps_args "$successor") || refuse 'successor harness command is unavailable'
case "$command_line" in
  *' app-server'|*' app-server '*) refuse 'use the successor pane foreground process for the transfer' ;;
esac
identity=$(fm_session_lock_retirement_identity "$owner") || refuse 'outgoing identity is unavailable'
next_identity=$(fm_session_lock_retirement_identity "$successor") || refuse 'successor identity is unavailable'
retired="$STATE/.lock-retired.$owner"
if [ -f "$retired" ]; then
  { IFS= read -r recorded; read -r previous; read -r marker; IFS= read -r recorded_next; } < "$retired"
  if [ "$recorded" = "$identity" ]; then
    [ "$previous" = "$successor" ] && [ "$marker" = "$start" ] && [ "$recorded_next" = "$next_identity" ] ||
      refuse 'retry the same prepared relay attempt'
  fi
fi
old_pane=$("$script_dir/fm-overseer-primary.sh" --locate "$owner")
new_pane=$("$script_dir/fm-overseer-primary.sh" --locate "$successor")

lock_wake_queue
python3 -B "$script_dir/fm-lock-transfer.py" "$FM_HOME" "$start" "$old_pane" "$new_pane" "$owner" "$successor"
[ "$(fm_session_lock_retirement_identity "$owner")" = "$identity" ] &&
  [ "$(fm_session_lock_retirement_identity "$successor")" = "$next_identity" ] ||
  refuse 'a harness changed before transfer'

umask 077
tmp=$(mktemp "$STATE/.lock-transfer.XXXXXX")
printf '%s\n' "$identity" "$successor" "$start" "$next_identity" > "$tmp"
mv -f -- "$tmp" "$retired"
tmp=$(mktemp "$STATE/.lock-transfer.XXXXXX")
printf '%s\n' "$successor" > "$tmp"
# Clear the old trusted id before switching owners. If interrupted here, the
# old lock still belongs to its real ancestry and can retry the same relay.
if [ -f "$STATE/.lock-session" ] && [ ! -L "$STATE/.lock-session" ]; then
  sidecar_tmp=$(mktemp "$STATE/.lock-transfer.XXXXXX")
  cp -- "$STATE/.lock-session" "$sidecar_tmp" || { rm -f -- "$sidecar_tmp"; exit 1; }
  sidecar=$sidecar_tmp
fi
rm -f -- "$STATE/.lock-session"
mv -f -- "$tmp" "$STATE/.lock"
echo "lock transferred: harness pid $successor"
