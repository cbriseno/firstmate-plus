#!/usr/bin/env bash
# Presence of config/local-operation defers this home's outbound fleet
# transport, startup network sweeps, stow cascade and notification adapter.
# The marker stays in the installed home across upgrades and session relays.
# Read it at each operation boundary, including subprocesses of older watches.
# Removing the marker deliberately restores normal routing and retries.

fm_local_operation() {  # <config-directory>
  [ -e "$1/local-operation" ] || [ -L "$1/local-operation" ]
}

# Fleet ssh calls to one host share a connection. Before 11 Dec every call
# paid a full handshake: the PC opened about 23 connections a minute to the
# remote host. FM_SSH_CONTROL=off connects directly. If this user's private
# control directory cannot be created or verified, calls connect directly.
fm_ssh_mux_options() {  # sets FM_SSH_MUX_OPTIONS
  local dir=${FM_SSH_CONTROL_DIR:-/tmp/fm-ssh-$UID}
  # shellcheck disable=SC2034 # Read by the sourcing transport.
  FM_SSH_MUX_OPTIONS=()
  [ "${FM_SSH_CONTROL:-on}" != off ] || return 0
  [ -d "$dir" ] || mkdir -m 700 "$dir" 2>/dev/null || [ -d "$dir" ] || return 0
  [ ! -L "$dir" ] && [ -O "$dir" ] || return 0
  # shellcheck disable=SC2034 # Read by the sourcing transport.
  FM_SSH_MUX_OPTIONS=(-o ControlMaster=auto -o "ControlPath=$dir/%C"
    -o "ControlPersist=${FM_SSH_CONTROL_PERSIST:-300}")
}
