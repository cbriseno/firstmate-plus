#!/usr/bin/env bash
# Operator installation facet of fm-captain-hold.sh. A private record beside
# the existing action card binds a ready branch, checkout and hold occurrence.
# The primary records a verified designation and the operator's correlated
# receipt. It can also record the first refused execution and announce it to
# both roles by a stable inbox request for this action occurrence.
# Completion observes Git under the action's control lock, then uses
# the normal captain-action resolution and dependency release.
# Reads and updates state owned by the sourcing captain-call command.
# shellcheck disable=SC2034,SC2153

OPERATOR_INSTALL_COMPLETION=0

install_record_path() {
  local path
  path=$(captain_call_path "$1") || return 1
  printf '%s/operator-install.json\n' "${path%/*}"
}

install_read_record() {
  local path=$1
  [ -f "$path" ] && [ ! -L "$path" ] && [ ! -L "${path%/*}" ] || return 1
  jq -ce 'select(.schema == "fm-operator-install.v1")' "$path"
}

install_write_record() {
  local path=$1 record=$2 tmp
  [ ! -L "${path%/*}" ] && [ ! -L "$path" ] || fail 'unsafe operator installation record'
  tmp=$(umask 077; mktemp "${path%/*}/.operator-install.XXXXXX") || fail 'cannot stage operator installation record'
  if ! printf '%s\n' "$record" > "$tmp" || ! mv -f -- "$tmp" "$path"; then
    rm -f -- "$tmp"
    fail 'cannot save operator installation record'
  fi
}

install_action_open() {
  [ "$(call_record_kind "$1")" = action ] &&
    [ "$(show_field "$TASK_SHOW_OUTPUT" state)" != 'done' ] &&
    [ "$(show_field_value "$TASK_SHOW_OUTPUT" hold_kind)" = captain ]
}

install_checkout_git() {
  GIT_NO_REPLACE_OBJECTS=1 GIT_OPTIONAL_LOCKS=0 git -C "$@"
}

command_install_bind() {
  case "$#:${5:-}" in 4:|5:--existing) ;; *) fail 'install-bind requires action, ship, checkout and full commit' ;; esac
  local id=$1 ship=$2 checkout=$3 revision=$4 origin identity path record existing blocked
  validate_slug action-id "$id"
  validate_slug ship-id "$ship"
  case "$id:$ship" in .*|*:.*) fail 'invalid installation task id' ;; esac
  [ "$id" != "$ship" ] || fail 'installation requires a separate action card'
  validate_one_line checkout "$checkout"
  case "$checkout" in /*) ;; *) fail 'installation checkout must be an absolute path' ;; esac
  checkout=$(CDPATH='' cd -- "$checkout" && pwd -P) || fail 'installation checkout is inaccessible'
  [[ "$revision" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] &&
    [ "$(install_checkout_git "$checkout" rev-parse --verify "$revision^{commit}" 2>/dev/null)" = "$revision" ] &&
    [ "$(install_checkout_git "$checkout" rev-parse --show-toplevel)" = "$checkout" ] ||
    fail 'installation requires a full commit from the project checkout'

  acquire_task_control_lock "$id"
  require_tasks_axi
  task_show_or_fail "$id" "open the installation action $id for its existing continuation first"
  origin=$(body_hold_origin "$(show_field_value "$TASK_SHOW_OUTPUT" body)")
  validate_slug continuation "$origin"
  [ "$origin" != "$id" ] && [ "$origin" != "$ship" ] || fail 'installation requires an independent continuation'
  path=$(install_record_path "$id") || fail 'cannot resolve installation record'
  if [ "${5:-}" = --existing ] && [ ! -f "$path" ]; then
    fail "installation action $id was never bound before the worktree went away"
  fi
  if [ -e "$path" ] || [ -L "$path" ]; then
    existing=$(install_read_record "$path") || fail "invalid installation record for $id"
    printf '%s\n' "$existing" | jq -e --arg ship "$ship" --arg checkout "$checkout" --arg revision "$revision" \
      --arg origin "$origin" \
      '.ship == $ship and .checkout == $checkout and .revision == $revision and .origin == $origin' >/dev/null ||
      fail "action $id is bound to another delivery"
    if [ "$(show_field "$TASK_SHOW_OUTPUT" state)" = 'done' ]; then
      [ "$(recorded_resolution_mode "$(show_field "$TASK_SHOW_OUTPUT" body)")" = action-completed ] ||
        fail "bound installation action $id was closed without completion"
      return 0
    fi
  fi
  install_action_open "$id" || fail "installation action $id must be open"
  identity=$(hold_lifecycle_identity "$(show_field "$TASK_SHOW_OUTPUT" body)")
  if [ -n "${existing:-}" ]; then
    [ "$(jq -r '.identity' <<< "$existing")" = "$identity" ] || fail "installation action $id changed occurrence"
  fi
  task_show_or_fail "$origin" "cannot read the existing installation continuation $origin"
  blocked=$(show_field_value "$TASK_SHOW_OUTPUT" blocked_by)
  if ! printf '%s\n' "$blocked" | tr ', ' '\n' | grep -Fxq -- "$id"; then
    fail "block the existing continuation $origin by action $id before handing off"
  fi
  if [ -z "${existing:-}" ]; then
    record=$(jq -cn --arg ship "$ship" --arg checkout "$checkout" --arg revision "$revision" \
      --arg identity "$identity" --arg origin "$origin" \
      '{schema:"fm-operator-install.v1", $ship, $checkout, $revision, $identity, $origin}') || return 1
    install_write_record "$path" "$record"
  fi
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-primary-action.sh" open \
    "$origin" "install-$id" "Action $id: verify the authorized operator and receipt, and escalate any missing evidence. Resume only after verifying installed $revision."
}

install_record_rejection() {  # <action-id> <path> <record> <operator> <revision> <exit> <receipt> [attempted-head]
  local id=$1 path=$2 record=$3 operator=$4 revision=$5 code=$6 receipt=$7
  local attempted=${8:-} checkout observed dirty clean=true request origin identity
  case "$code" in ''|0*|*[!0-9]*) fail 'installation rejection requires an exit code from 1 through 255' ;; esac
  [ "${#code}" -le 3 ] && [ "$code" -le 255 ] || fail 'installation rejection requires an exit code from 1 through 255'
  jq -e --arg operator "$operator" --arg revision "$revision" \
    '.operator == $operator and .revision == $revision' >/dev/null <<< "$record" ||
    fail 'rejection must match the designated operator and exact delivery'

  if ! jq -e '.rejection != null' >/dev/null <<< "$record"; then
    checkout=$(jq -er '.checkout' <<< "$record") || return 1
    [ "$(install_checkout_git "$checkout" rev-parse --show-toplevel)" = "$checkout" ] ||
      fail "cannot verify installation checkout of $id"
    observed=$(install_checkout_git "$checkout" rev-parse --verify HEAD) || fail "cannot read installed HEAD for $id"
    dirty=$(install_checkout_git "$checkout" status --porcelain) || fail "cannot verify installed checkout for $id"
    [ -z "$dirty" ] || clean=false
    record=$(jq -ce --arg receipt "$receipt" --arg observed_head "$observed" \
      --argjson exit_code "$code" --argjson checkout_clean "$clean" --arg attempted_head "$attempted" \
      '. + {rejection: ({$receipt, $exit_code, $observed_head, $checkout_clean} +
        (if $attempted_head == "" then {} else {$attempted_head} end))}' <<< "$record") || return 1
    install_write_record "$path" "$record" || return 1
  fi
  origin=$(jq -er '.origin' <<< "$record") || return 1
  identity=$(jq -er '.identity' <<< "$record") || return 1
  code=$(jq -er '.rejection.exit_code' <<< "$record") || return 1
  request=$(sha256_text "$id:$identity") || return 1
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-inbox.sh" note \
    --request-id "install-rejection-$request" -- \
    "Installation rejection for $origin: $id, operator $operator, exit $code. Review the first receipt in the installation action. Resume only after verifying installed $revision."
}

command_install_update() {
  local operation=$1 id operator reference revision path record checkout identity
  shift
  case "$operation:$#" in assign:3|receive:4|reject:5|merge-rejection:5) ;; *) fail "invalid install-$operation arguments" ;; esac
  id=$1 operator=$2 reference=${!#}
  validate_slug action-id "$id"
  case "$id" in .*) fail 'invalid action id' ;; esac
  validate_slug operator-id "$operator"
  [ "$operation" = merge-rejection ] || validate_one_line evidence-reference "$reference"
  acquire_task_control_lock "$id"
  require_tasks_axi
  task_show_or_fail "$id" "installation action $id is absent"
  install_action_open "$id" || fail "installation action $id is no longer open"
  path=$(install_record_path "$id") || fail 'cannot resolve installation record'
  record=$(install_read_record "$path") || fail "installation action $id has no readable handoff"
  [ "$(jq -r '.identity' <<< "$record")" = "$(hold_lifecycle_identity "$(show_field "$TASK_SHOW_OUTPUT" body)")" ] ||
    fail "installation action $id changed occurrence"
  case "$operation" in
    assign)
      record=$(jq -ce --arg operator "$operator" --arg reference "$reference" '
        select(.operator == null or (.operator == $operator and .designation == $reference))
        | . + {operator:$operator, designation:$reference}' <<< "$record") ||
        fail "installation action $id already has a different designation" ;;
    receive)
      revision=$3
      record=$(jq -ce --arg operator "$operator" --arg revision "$revision" --arg reference "$reference" '
        select(.operator == $operator and .revision == $revision and (.receipt == null or .receipt == $reference))
        | . + {receipt:$reference}' <<< "$record") ||
        fail 'receipt must match the designated operator and exact delivery' ;;
    reject)
      install_record_rejection "$id" "$path" "$record" "$operator" "$3" "$4" "$reference"
      return ;;
    merge-rejection)
      [ "$(jq -er '.ship' <<< "$record")" = "$2" ] || fail 'installation rejection belongs to a different task'
      checkout=$(jq -er '.checkout' <<< "$record") || return 1
      [ -z "$5" ] || [ "$5" -ef "$checkout" ] || fail 'installation rejection belongs to a different checkout'
      [[ -z "$4" || "$4" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || fail 'invalid attempted merge revision'
      operator=$(jq -er '.operator' <<< "$record") || fail 'installation rejection needs a designated operator'
      revision=$(jq -er '.revision' <<< "$record") || return 1
      identity=$(jq -er '.identity' <<< "$record") || return 1
      reference=$(sha256_text "$id:$identity") || return 1
      install_record_rejection "$id" "$path" "$record" "$operator" "$revision" "$3" "fm-merge-local:$reference" "$4"
      return ;;
  esac
  install_write_record "$path" "$record"
}

install_check_completion() {
  local id=$1 state=$2 body=$3 path record checkout revision actual clean identity
  path=$(install_record_path "$id") || fail 'cannot resolve installation record'
  [ -e "$path" ] || [ -L "$path" ] || return 0
  record=$(install_read_record "$path") || fail "invalid installation record for $id"
  jq -e '.operator and .designation and .receipt' >/dev/null <<< "$record" ||
    fail "action $id still needs a designated operator and correlated receipt"
  identity=$(hold_lifecycle_identity "$body")
  # The native close can be retried after its own resolution was written.
  if [ "$(recorded_resolution_mode "$body" || true)" = action-completed ]; then
    identity="${identity%#*}#$(("${identity##*#}" - 1))"
  fi
  if [ "$state" != 'done' ]; then
    [ "$(jq -r '.identity' <<< "$record")" = "$identity" ] || fail "installation action $id changed occurrence"
    checkout=$(jq -r '.checkout' <<< "$record")
    revision=$(jq -r '.revision' <<< "$record")
    actual=$(install_checkout_git "$checkout" rev-parse --verify HEAD) || fail "cannot read installed HEAD for $id"
    [ "$(install_checkout_git "$checkout" rev-parse --show-toplevel)" = "$checkout" ] &&
      [ "$actual" = "$revision" ] || fail "installation of $revision is pending (observed $actual)"
    clean=$(install_checkout_git "$checkout" status --porcelain) || fail "cannot verify installed checkout for $id"
    [ -z "$clean" ] || fail "installed checkout for $id is not clean"
  fi
  DECISION_TEXT=$(printf '%s\n\nVerified installation record: %s' "$DECISION_TEXT" "$record")
  DECISION_DIGEST=$(sha256_text "$DECISION_TEXT")
  OPERATOR_INSTALL_COMPLETION=1
}

install_retire_obligation() {
  local id=$1 path record origin
  path=$(install_record_path "$id") || return 1
  [ -e "$path" ] || return 0
  record=$(install_read_record "$path") || return 1
  origin=$(jq -er '.origin' <<< "$record") || return 1
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-primary-action.sh" resolve "$origin" "install-$id"
}
