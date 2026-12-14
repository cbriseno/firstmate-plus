#!/usr/bin/env bash
# Usage: fm-primary-launch.sh <codex|claude> [native CLI arguments...]
# Start Firstmate from its checkout and forward native options, prompts and
# resume selectors unchanged. FM_HOME points at a separate operational home
# when needed. Pick a Codex model with --model/-m or -c model=NAME to use
# its managed window.
# Caller-supplied Codex -c overrides follow the managed defaults.
# A Claude primary gets the permission mode config/claude-permission-mode gives
# workers (absent means bypass) unless the caller chose one.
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
    exec "$root/bin/fm-codex-primary.sh" "${managed[@]}" "$@"
    ;;
  claude)
    export DISABLE_AUTO_COMPACT=${DISABLE_AUTO_COMPACT-1}
    if [ "$claude_permission" = 0 ]; then
      mode=bypass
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
    exec claude "$@"
    ;;
esac
