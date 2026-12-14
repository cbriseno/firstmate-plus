#!/usr/bin/env bash
# Codex native supervision binding. Sourced only.
# The qualified local launcher supplies the endpoint. A native hook binds
# the thread under the home lock. Legacy operator bindings remain readable.

_FM_CODEX_NATIVE_DIR=${BASH_SOURCE[0]%/*}
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$_FM_CODEX_NATIVE_DIR/fm-primary-scope-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$_FM_CODEX_NATIVE_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$_FM_CODEX_NATIVE_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-check-lib.sh
. "$_FM_CODEX_NATIVE_DIR/fm-check-lib.sh"
# shellcheck source=bin/fm-supervision-engine-lib.sh
. "$_FM_CODEX_NATIVE_DIR/fm-supervision-engine-lib.sh"

fm_codex_native_attach() ( # <root> <state> <config> <session ID from native hook>
  local root=$1 state=$2 config=$3 session=$4 file pid proof identity home tmp='' dialect
  [ -n "${FM_CODEX_NATIVE_ENDPOINT:-}" ] && [ -x "${FM_CODEX_NATIVE_EXE:-}" ] || return 1
  fm_primary_scope_matches "$root" "$state" && fm_session_lock_owned_by_self "$state" || return 1
  fm_supervision_host_enabled "$config" codex && return 1
  dialect='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
  [[ $session =~ $dialect ]] || return 1
  pid=$(cat "$state/.lock") || return 1
  identity=$(fm_pid_identity "$pid") || return 1
  home=$(cd "${CODEX_HOME:-$HOME/.codex}" && pwd -P) || return 1
  file="$state/.codex-native-binding.json"
  fm_lock_acquire_wait_bounded "$file.lock" 5 || return 1
  trap '[ -z "$tmp" ] || rm -f -- "$tmp"; fm_lock_release "$file.lock"' EXIT
  [ ! -L "$file" ] || return 1
  if [ -f "$file" ] && jq -e --arg remote "$FM_CODEX_NATIVE_ENDPOINT" '.remote == $remote' "$file" >/dev/null; then
    jq -e --arg session "$session" --arg identity "$identity" \
      '.thread_id == $session and .owner_identity == $identity' "$file" >/dev/null
    return $?
  fi
  local rpc="$_FM_CODEX_NATIVE_DIR/fm-codex-native-rpc.py"
  local args=(--executable "$FM_CODEX_NATIVE_EXE" --remote "$FM_CODEX_NATIVE_ENDPOINT" --owner-pid "$pid")
  proof=$(fm_run_timed 5 python3 -B "$rpc" owner "${args[@]}") || return 1
  fm_run_timed 6 python3 -B "$rpc" inspect "${args[@]}" --home "$root" \
    --thread "$session" --socket-owner "$proof" >/dev/null || return 1
  tmp=$(mktemp "$state/.codex-native-bind.XXXXXX") || return 1
  jq -n --arg session "$session" --arg pid "$pid" --arg identity "$identity" \
    --arg bin "$FM_CODEX_NATIVE_EXE" --arg home "$home" --arg remote "$FM_CODEX_NATIVE_ENDPOINT" \
    --argjson proof "$proof" '{schema:2,thread_id:$session,session_id:$session,owner_pid:$pid,
      owner_identity:$identity,executable:$bin,codex_home:$home,remote:$remote,proof:$proof}' > "$tmp" \
    && fm_session_lock_owned_by_self "$state" "$pid" && mv -f "$tmp" "$file"
)

fm_codex_native_binding() { # <root> <home> <state> <config> [Stop JSON]; sets FM_CN_* on success
  local root=$1 home=$2 state=$3 config=$4 file data device pid identity digest folder
  FM_CN_PROOF=
  file="$config/codex-native-supervision.json"
  folder=$config
  if [ -n "${FM_CODEX_NATIVE_ENDPOINT:-}" ]; then
    file="$state/.codex-native-binding.json"
    folder=$state
  fi
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  command -v jq >/dev/null 2>&1 && command -v perl >/dev/null 2>&1 \
    && command -v python3 >/dev/null 2>&1 || return 1
  fm_primary_scope_matches "$root" "$state" || return 1
  # A configured host keeps its existing arm owner; this increment does not
  # adapt its lifecycle or away/quiet routing.
  fm_supervision_host_enabled "$config" codex && return 1
  device=$(fm_pr_file_device "$folder") || return 1
  fm_pr_private_file_valid "$file" 600 "$device" || return 1
  digest=$(fm_custom_check_sha256 "$file") || return 1
  data=$(jq -er --arg remote "${FM_CODEX_NATIVE_ENDPOINT:-}" --arg exe "${FM_CODEX_NATIVE_EXE:-}" '
    def uuid: type == "string" and test("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$");
    def path: type == "string" and startswith("/") and (test("[\u0000-\u001f]") | not);
    select(if $remote == "" then .schema == 1 and .cli_version == "0.164.0"
           else .schema == 2 and .remote == $remote and .executable == $exe end) |
    select((.thread_id | uuid) and (.session_id | uuid) and .thread_id == .session_id) |
    select((.owner_pid | type) == "string" and (.owner_pid | test("^[1-9][0-9]*$"))) |
    select((.owner_identity | type) == "string" and (.owner_identity | length) > 0 and (.owner_identity | test("[\u0000-\u001f]") | not)) |
    select((.executable | path) and (.codex_home | path)) |
    select((.remote | type) == "string" and (.remote | test("^unix://(/[^\u0000-\u001f]+)?$"))) |
    (if .schema == 2 then (.proof | select(type == "array") | tojson)
     else (.executable_sha256 | select(type == "string" and test("^[0-9a-f]{64}$"))) end) as $seal |
    [.thread_id,.session_id,.owner_pid,.owner_identity,.executable,$seal,.remote,.codex_home] | @tsv
  ' "$file" 2>/dev/null) || return 1
  # shellcheck disable=SC2034 # Binding fields are consumed by the hook owner.
  IFS=$'\t' read -r FM_CN_THREAD FM_CN_SESSION FM_CN_ANCHOR FM_CN_ANCHOR_ID FM_CN_BIN FM_CN_BIN_HASH FM_CN_REMOTE FM_CN_HOME <<< "$data"
  # Native hooks inherit the app-server environment, not the tool's thread
  # injection. A root Stop payload identifies its thread; descendant turns use
  # SubagentStop. Tool-side probes still require their own thread context.
  if [ "$#" -eq 5 ]; then
    fm_codex_native_payload "$5" || return 1
  else
    [ "${CODEX_THREAD_ID:-${FM_CODEX_NATIVE_START_SESSION:-}}" = "$FM_CN_THREAD" ] || return 1
  fi
  [ -d "$FM_CN_HOME" ] && [ -x "$FM_CN_BIN" ] || return 1
  pid=$(cat "$state/.lock" 2>/dev/null) || return 1
  [ "$pid" = "$FM_CN_ANCHOR" ] || return 1
  identity=$(fm_pid_identity "$pid") || return 1
  [ "$identity" = "$FM_CN_ANCHOR_ID" ] || return 1
  if [ -n "${FM_CODEX_NATIVE_ENDPOINT:-}" ]; then
    # Every RPC validates the process, executable and its connected socket.
    # shellcheck disable=SC2034 # Read by the Stop owner and live guard.
    FM_CN_PROOF=$FM_CN_BIN_HASH
    [ "$(python3 -B "$_FM_CODEX_NATIVE_DIR/fm-codex-native-rpc.py" owner --require-ancestor \
      --owner-pid "$pid" --executable "$FM_CN_BIN" --remote "$FM_CN_REMOTE" 2>/dev/null)" = "$FM_CN_PROOF" ] || return 1
  else
    fm_session_lock_owned_by_self "$state" || return 1
    [ "$("$_FM_CODEX_NATIVE_DIR/fm-harness.sh" 2>/dev/null)" = codex ] || return 1
    [ "/proc/$pid/exe" -ef "$FM_CN_BIN" ] || return 1
    [ "$(fm_custom_check_sha256 "$FM_CN_BIN")" = "$FM_CN_BIN_HASH" ] || return 1
  fi
  [ "$(fm_custom_check_sha256 "$file")" = "$digest" ] || return 1
  # shellcheck disable=SC2034 # Consumed by the hook owner.
  FM_CN_BINDING=$digest
  # home is explicit even when the code root is elsewhere.
  [ -d "$home" ]
}

fm_codex_native_payload() { # <payload>; binding must already be loaded
  # shellcheck disable=SC2034 # Consumed by the hook owner.
  FM_CN_TURN=$(printf '%s' "$1" | jq -er --arg session "$FM_CN_SESSION" '
    select(.hook_event_name == "Stop" and .session_id == $session) |
    .turn_id | select(type == "string" and length > 0 and length < 200 and (test("[\u0000-\u001f]") | not))
  ' 2>/dev/null) || return 1
}

# Legacy intent belongs to the process recorded by that selection. An older
# declaration must survive an ordinary restart without owning its wake queue.
# 0 current, 1 absent or retired, 2 unverified.
fm_codex_legacy_selection() { # <config> <current lock PID>
  local config=$1 pid=$2 file device data owner identity current executable
  file="$config/codex-native-supervision.json"
  [ -e "$file" ] || [ -L "$file" ] || return 1
  [ "$(uname -s)" = Linux ] || return 1
  device=$(fm_pr_file_device "$config") || return 2
  fm_pr_private_file_valid "$file" 600 "$device" || return 2
  data=$(jq -er 'select(.schema == 1 and .cli_version == "0.164.0") |
    [(.owner_pid | strings | select(test("^[1-9][0-9]*$"))),
     (.owner_identity | strings | select(length > 0)),
     (.executable | strings | select(startswith("/")))] | select(length == 3) | @tsv' \
    "$file" 2>/dev/null) || return 2
  IFS=$'\t' read -r owner identity executable <<< "$data"
  [ "$owner" = "$pid" ] || return 1
  current=$(fm_pid_identity "$pid") || return 2
  [ "$identity" = "$current" ] && [ "/proc/$pid/exe" -ef "$executable" ] || return 2
}

fm_codex_drain_selection() { # <config> <state> <current lock PID>
  local config=$1 state=$2 pid=$3 rc=0
  fm_supervision_host_enabled "$config" codex && return 1
  python3 -B "$_FM_CODEX_NATIVE_DIR/fm-codex-native-rpc.py" selected \
    --state "$state" --owner-pid "$pid" >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0) return 0 ;;
    1) fm_codex_legacy_selection "$config" "$pid" ;;
    *) return 2 ;;
  esac
}

fm_codex_native_required() { # <root> <state> <config> <payload>; intent, not owner proof
  local root=$1 state=$2 config=$3 payload=$4 file device pid selection=0
  file="$config/codex-native-supervision.json"
  if [ -n "${FM_CODEX_NATIVE_ENDPOINT:-}" ]; then
    fm_primary_scope_matches "$root" "$state" || return 1
    [ ! -e "$state/.afk" ] || return 1
    fm_supervision_host_enabled "$config" codex && return 1
    jq -ne --argjson stop "$payload" '
      $stop.hook_event_name == "Stop" and ($stop.session_id | type == "string")' >/dev/null || return 1
    file="$state/.codex-native-binding.json"
    [ -f "$file" ] || return 0
    jq -e --argjson stop "$payload" --arg remote "$FM_CODEX_NATIVE_ENDPOINT" '
      .remote != $remote or .thread_id == $stop.session_id' "$file" >/dev/null
    return $?
  fi
  [ -f "$file" ] && [ ! -L "$file" ] && [ "$(uname -s)" = Linux ] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  fm_primary_scope_matches "$root" "$state" || return 1
  [ ! -e "$state/.afk" ] || return 1
  fm_supervision_host_enabled "$config" codex && return 1
  device=$(fm_pr_file_device "$config") || return 1
  fm_pr_private_file_valid "$file" 600 "$device" || return 1
  if [ -f "$state/.lock" ] && [ ! -L "$state/.lock" ] && IFS= read -r pid < "$state/.lock" &&
    [[ $pid =~ ^[1-9][0-9]*$ ]]; then
    fm_codex_legacy_selection "$config" "$pid" || selection=$?
  fi
  [ "$selection" -ne 1 ] || return 1
  # Select only this explicit root. Invalid owner/turn/lease evidence must not
  # make its native requirement disappear; full validation remains separate.
  jq -e --argjson payload "$payload" '
    select(.schema == 1 and (.thread_id | type) == "string") |
    select(.thread_id | test("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")) |
    select(.session_id == .thread_id and $payload.hook_event_name == "Stop" and $payload.session_id == .thread_id)
  ' "$file" >/dev/null 2>&1 || return 1
  [ "$("$_FM_CODEX_NATIVE_DIR/fm-harness.sh" 2>/dev/null)" = codex ]
}
