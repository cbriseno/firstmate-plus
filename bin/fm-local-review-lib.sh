#!/usr/bin/env bash
# fm-local-review.sh owns the record. A lock-free read observes one complete
# version. Ref-changing callers take the review writer's lock at the final gate.
fm_local_review_landing_check() { # <code-bin> <state> <delivery> <head>
  local directory="$2/local-reviews" record="$2/local-reviews/$3.json"
  if [ -L "$directory" ]; then
    printf '%s\n' 'local review directory is unsafe'
    return 1
  fi
  [ -e "$record" ] || [ -L "$record" ] || return 0
  FM_HOME="${FM_HOME:-${2%/*}}" FM_STATE_OVERRIDE="$2" bash "$1/fm-local-review.sh" landing "$3" "$4"
}

fm_local_review_open_action() { # <state> <delivery>
  local action
  for action in "$1/primary-actions/$2"/*; do
    [ ! -f "$action" ] || return 0
  done
  return 1
}
