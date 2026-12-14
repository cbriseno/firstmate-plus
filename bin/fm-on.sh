#!/usr/bin/env bash
# Execute one tracked Firstmate command in a configured remote secondmate home.
#
# Usage:
#   fm-on.sh [--stdin] [--expect-route <host> <root> <home>] <secondmate-id|unambiguous-ssh-alias> <fm-command> [args...]
#
# Routes come only from remote records in data/secondmates.md. A record names an
# SSH config alias, remote Firstmate code root, and remote FM_HOME. A host alias
# may be used directly only when exactly one record selects it; an ambiguous
# alias is refused. The command must be a genuine executable in this checkout's
# bin/fm-*.sh namespace. No per-command table exists.
# A caller that sampled the registry can pin the route to that observation.
# If the registry changed before resolution, the command fails before transport.
#
# argv is encoded as one NUL-delimited stream and passed through the fixed
# fm-remote-entrypoint.sh. The remote command's stdin is /dev/null by default,
# because remote staging captures stdin to EOF and an open caller stream would
# block staging indefinitely; a payload caller passes --stdin to forward its
# own stream as the job's bounded input. stdout and stderr remain separate, and
# ssh's exit status is returned unchanged. OpenSSH never receives an auto-retry
# instruction here. Exit 255 therefore means unavailable transport or unknown
# remote completion and must be reconciled by the semantic caller, never
# blindly repeated by this layer.
# Before streaming a task source batch this route proves the receiving home
# and task using the same resolved SSH destination for both calls.
# A --delegated-from add carries the parent's proven ancestry; while this home
# is under a general pause it first grants, in the receiving home, each
# exemption on that ancestry (fm-pause-general.sh allow-task).
#
# The SSH alias keeps normal public-key and strict host-key policy in ~/.ssh.
# This command explicitly disables agent forwarding, forwarding setup, and
# configured SendEnv patterns. The remote entrypoint executes the selected
# command under an empty environment with only its fixed runtime values.
#
# ServerAliveInterval/ServerAliveCountMax arm dead-peer detection so a vanished
# peer (a reboot, a dropped link) becomes a bounded ssh failure (exit 255)
# instead of an indefinite hang on a half-open TCP connection. The remote
# sshd answers keepalive probes independently of whatever the remote command
# is doing, so a legitimately long-but-alive remote command is never falsely
# killed. FM_SSH_ALIVE_INTERVAL and FM_SSH_ALIVE_COUNT_MAX override the
# defaults; the worst-case detection window is roughly interval * count.
# ConnectTimeout bounds the connection itself the same way: a host that is off
# the route (booted into another system, firewalled) otherwise holds each call,
# including the watcher's liveness probe, for the kernel's two-minute TCP
# retry. FM_SSH_CONNECT_TIMEOUT overrides its 15 seconds.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
REG="$DATA/secondmates.md"
PROTOCOL=1

# shellcheck source=bin/fm-local-operation-lib.sh
. "$SCRIPT_DIR/fm-local-operation-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"

die() { printf 'error: %s\n' "$1" >&2; exit 1; }
usage() { sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

require_transport() {
  if fm_local_operation "$CONFIG"; then
    printf 'remote transport deferred by %s/local-operation\n' "$CONFIG" >&2
    exit 255
  fi
}

encode_base64() {
  base64 | tr -d '\n'
}

STDIN_MODE=closed
if [ "${1:-}" = --stdin ]; then
  STDIN_MODE=caller
  shift
fi
EXPECT_ROUTE=0
if [ "${1:-}" = --expect-route ]; then
  [ "$#" -ge 6 ] || usage
  EXPECT_ROUTE=1
  EXPECT_HOST=$2 EXPECT_ROOT=$3 EXPECT_HOME=$4
  shift 4
fi
[ "$#" -ge 2 ] || usage
require_transport
ROUTE=$1
COMMAND=$2
shift 2

case "$ROUTE" in ''|-*|*[!A-Za-z0-9._-]*) die "remote route must be a safe secondmate id or SSH alias: $ROUTE" ;; esac
case "$COMMAND" in
  fm-*.sh) ;;
  *) die "remote command must be a basename in the fm-*.sh namespace: $COMMAND" ;;
esac
case "$COMMAND" in */*|*..*) die "remote command must not contain a path or traversal: $COMMAND" ;; esac
LOCAL_COMMAND="$FM_ROOT/bin/$COMMAND"
[ -f "$LOCAL_COMMAND" ] && [ ! -L "$LOCAL_COMMAND" ] && [ -x "$LOCAL_COMMAND" ] \
  || die "remote command is not a genuine tracked executable in this Firstmate checkout: $COMMAND"
git -C "$FM_ROOT" ls-files --error-unmatch "bin/$COMMAND" >/dev/null 2>&1 \
  || die "remote command is not tracked by this Firstmate checkout: $COMMAND"
[ -f "$REG" ] && [ ! -L "$REG" ] || die "no safe secondmate registry at $REG"

MATCHES=0
HOST=
ROOT=
HOME_PATH=
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in '- '*) ;; *) continue ;; esac
  secondmate_registry_parse_line "$line" || die "malformed secondmate registry entry: $line"
  [ "$SECONDMATE_REGISTRY_REMOTE" -eq 1 ] || continue
  if [ "$SECONDMATE_REGISTRY_ID" = "$ROUTE" ] || [ "$SECONDMATE_REGISTRY_HOST" = "$ROUTE" ]; then
    MATCHES=$((MATCHES + 1))
    HOST=$SECONDMATE_REGISTRY_HOST
    ROOT=$SECONDMATE_REGISTRY_ROOT
    HOME_PATH=$SECONDMATE_REGISTRY_HOME
  fi
done < "$REG"
[ "$MATCHES" -gt 0 ] || die "no remote secondmate or SSH alias matches '$ROUTE'"
[ "$MATCHES" -eq 1 ] || die "remote route '$ROUTE' is ambiguous across $MATCHES configured secondmates; use a secondmate id"
if [ "$EXPECT_ROUTE" -eq 1 ] &&
  { [ "$HOST" != "$EXPECT_HOST" ] || [ "$ROOT" != "$EXPECT_ROOT" ] || [ "$HOME_PATH" != "$EXPECT_HOME" ]; }; then
  die "remote route '$ROUTE' changed since it was read"
fi
case "$HOST" in ''|-*|*[!A-Za-z0-9._-]*) die "configured SSH alias is unsafe: $HOST" ;; esac
case "$ROOT" in /*) ;; *) die "configured remote root is not absolute: $ROOT" ;; esac
case "$HOME_PATH" in /*) ;; *) die "configured remote home is not absolute: $HOME_PATH" ;; esac
case "$ROOT$HOME_PATH" in *$'\n'*|*$'\r'*|*$'\t'*) die "configured remote root or home contains control characters" ;; esac
for configured_path in "$ROOT" "$HOME_PATH"; do
  case "/$configured_path/" in */../*|*/./*) die "configured remote root or home contains traversal components" ;; esac
  case "$configured_path" in *'//'*) die "configured remote root or home contains an empty path component" ;; esac
done

ROOT_B64=$(printf '%s' "$ROOT" | encode_base64)
HOME_B64=$(printf '%s' "$HOME_PATH" | encode_base64)
# A remote home can have the child without its parent. Carry the registered
# ancestry with the explicit delegation, before encoding the usual argv.
# During this home's general pause the delegation also carries each exemption
# of that ancestry, so the receiving home admits the direction's work.
CARRIED_GRANTS=()
if [ "$COMMAND" = fm-tasks-axi.sh ] && [[ ${1:-} =~ ^(add|create|accept|public-followup)$ ]]; then
  args=("$@")
  for ((i=0; i+1<$#; i++)); do
    if [ "${args[i]}" = --delegated-from ]; then
      args[i+1]=$(FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$DATA" \
        bash "$FM_ROOT/bin/fm-tasks-axi.sh" delegation-lineage "${args[i+1]}") ||
        die "cannot verify delegation ancestry for ${args[i+1]}"
      PAUSE_RECORD="${FM_STATE_OVERRIDE:-$FM_HOME/state}/.pause-general"
      if [ -f "$PAUSE_RECORD" ] && [ -z "${FM_TASK_ID:-}" ] && [ "${FM_AUTODISPATCH:-0}" != 1 ]; then
        while IFS= read -r exempt || [ -n "$exempt" ]; do
          case "$exempt" in ''|*/*) continue ;; esac
          case "/${args[i+1]}/" in *"/$exempt/"*) CARRIED_GRANTS+=("$exempt") ;; esac
        done < <(tail -n +3 "$PAUSE_RECORD")
      fi
      set -- "${args[@]}"
      break
    fi
  done
fi
SSH_BIN=${FM_SSH_BIN:-ssh}
ALIVE_INTERVAL=${FM_SSH_ALIVE_INTERVAL:-15}
ALIVE_COUNT_MAX=${FM_SSH_ALIVE_COUNT_MAX:-3}
CONNECT_TIMEOUT=${FM_SSH_CONNECT_TIMEOUT:-15}
case "$ALIVE_INTERVAL" in ''|*[!0-9]*) die "FM_SSH_ALIVE_INTERVAL must be a positive integer: $ALIVE_INTERVAL" ;; esac
case "$ALIVE_COUNT_MAX" in ''|*[!0-9]*) die "FM_SSH_ALIVE_COUNT_MAX must be a positive integer: $ALIVE_COUNT_MAX" ;; esac
[ "$ALIVE_INTERVAL" -gt 0 ] || die "FM_SSH_ALIVE_INTERVAL must be a positive integer: $ALIVE_INTERVAL"
[ "$ALIVE_COUNT_MAX" -gt 0 ] || die "FM_SSH_ALIVE_COUNT_MAX must be a positive integer: $ALIVE_COUNT_MAX"
case "$CONNECT_TIMEOUT" in ''|*[!0-9]*|0) die "FM_SSH_CONNECT_TIMEOUT must be a positive integer: $CONNECT_TIMEOUT" ;; esac

fm_ssh_mux_options
SSH_ARGS=(
  ${FM_SSH_MUX_OPTIONS[@]+"${FM_SSH_MUX_OPTIONS[@]}"}
  -o ForwardAgent=no
  -o ClearAllForwardings=yes
  -o 'SendEnv=-*'
  -o "ServerAliveInterval=$ALIVE_INTERVAL"
  -o "ServerAliveCountMax=$ALIVE_COUNT_MAX"
  -o "ConnectTimeout=$CONNECT_TIMEOUT"
  -- "$HOST" fm-remote-entrypoint.sh "$PROTOCOL" "$ROOT_B64" "$HOME_B64"
)
if [ "$STDIN_MODE" = caller ] && [ "$COMMAND" = fm-remote-file.sh ] && [ "${1:-}" = receive-task-sources ]; then
  [ "$#" -eq 4 ] || die "task source receive requires recipient, task and SHA-256"
  PREFLIGHT_B64=$(printf '%s\0' "$COMMAND" check-task-sources "$2" "$3" | encode_base64)
  require_transport
  "$SSH_BIN" "${SSH_ARGS[@]}" "$PREFLIGHT_B64" < /dev/null
fi
for grant in ${CARRIED_GRANTS[@]+"${CARRIED_GRANTS[@]}"}; do
  GRANT_B64=$(printf '%s\0' fm-pause-general.sh --home-only allow-task "$grant" | encode_base64)
  require_transport
  "$SSH_BIN" "${SSH_ARGS[@]}" "$GRANT_B64" < /dev/null ||
    die "cannot carry the pause exemption of $grant to $ROUTE; the piece was not delegated"
done
ARGV_B64=$(printf '%s\0' "$COMMAND" "$@" | encode_base64)
require_transport
if [ "$STDIN_MODE" = caller ]; then
  exec "$SSH_BIN" "${SSH_ARGS[@]}" "$ARGV_B64"
fi
exec "$SSH_BIN" "${SSH_ARGS[@]}" "$ARGV_B64" < /dev/null
