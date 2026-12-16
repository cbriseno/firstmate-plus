#!/usr/bin/env bash
# Usage: fm-primary-launch.sh <codex|claude> [native CLI arguments...]
# Start Firstmate from its checkout and forward native options, prompts and
# resume selectors unchanged. FM_HOME points at a separate operational home
# when needed. Pick a Codex model with --model/-m or -c model=NAME to use
# its managed window.
# Caller-supplied Codex -c overrides follow the managed defaults.
# Use an explicit config/claude-permission-mode unless the caller chose a mode.
# Otherwise let the installed Claude client use its own policy.
set -eu

root=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
harness=${1:-}
case "$harness" in
  -h|--help)
    sed -n '2,8s/^# //p' "${BASH_SOURCE[0]}"
    exit 0
    ;;
  codex|claude) shift ;;
  *)
    echo 'Usage: fm-primary-launch.sh <codex|claude> [native CLI arguments...]' >&2
    exit 2
    ;;
esac
export FM_HOME=${FM_HOME:-$root}
config=${FM_CONFIG_OVERRIDE:-$FM_HOME/config}
cd -- "$root"

# A terminal-hosted relay starts a fresh process tree outside the watcher's
# CPU mask. Bind the primary before it creates either the TUI or its server.
launch_primary() {
  if [ -f "$config/desktop-reserve" ] && [ -f "$root/bin/fm_background.py" ]; then
    exec python3 -IB "$root/bin/fm_background.py" --primary "$config" "$@"
  fi
  exec "$@"
}

model=
model_config=
next=
claude_settings=0
claude_permission=0
for arg in "$@"; do
  case "$next" in
    model) model=$arg; next=; continue ;;
    config) value=$arg; next= ;;
    *)
      case "$arg" in
        --) break ;;
        --model|-m) next=model; continue ;;
        --model=*) model=${arg#*=}; continue ;;
        -m?*) model=${arg#-m}; continue ;;
        -c|--config) next=config; continue ;;
        --config=*) value=${arg#*=} ;;
        -c?*) value=${arg#-c} ;;
        --settings|--settings=*) claude_settings=1; continue ;;
        --permission-mode|--permission-mode=*|--dangerously-skip-permissions) claude_permission=1; continue ;;
        *) continue ;;
      esac
      ;;
  esac
  if [[ "$value" =~ ^model[[:blank:]]*=[[:blank:]]*[\"\']?([a-zA-Z0-9_.-]+)[\"\']?[[:blank:]]*$ ]]; then
    model_config=${BASH_REMATCH[1]}
  fi
done

case "$harness" in
  codex)
    values=$(python3 -I "$root/bin/fm-codex-launch-config.py" "$config" "$root" "${model:-$model_config}")
    managed=()
    while IFS= read -r value; do
      managed+=(-c "$value")
    done <<< "$values"
    launch_primary "$root/bin/fm-codex-primary.sh" "${managed[@]}" "$@"
    ;;
  claude)
    export DISABLE_AUTO_COMPACT=${DISABLE_AUTO_COMPACT-1}
    if [ "$claude_permission" = 0 ]; then
      mode=
      [ ! -f "$config/claude-permission-mode" ] ||
        mode=$(tr -d '[:space:]' <"$config/claude-permission-mode" 2>/dev/null) || mode=
      case "$mode" in
        bypass) set -- --dangerously-skip-permissions "$@" ;;
        auto) set -- --permission-mode auto "$@" ;;
      esac
    fi
    if [ "$claude_settings" = 0 ] && [ "$DISABLE_AUTO_COMPACT" = 1 ]; then
      set -- --settings '{"autoCompactEnabled":false}' "$@"
    fi
    launch_primary claude "$@"
    ;;
esac
