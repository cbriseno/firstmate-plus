#!/usr/bin/env bash
# Suite environment shared by local/remote runners and direct fixture tests.
# The runner owns the disposable root and fails the suite if a child records
# an attempt to reselect the caller's home or its redirected destinations.

fm_test_physical_path() (
  local path=$1 tail='' link hops=0
  while :; do
    if [ -d "$path" ]; then
      CDPATH='' cd -P -- "$path" || return 1
      path="${PWD%/}$tail"
      printf '%s\n' "${path:-/}"
      return
    fi
    if [ -L "$path" ]; then
      hops=$((hops + 1))
      [ "$hops" -le 40 ] || return 1
      link=$(readlink "$path") || return 1
      case "$link" in /*) path=$link ;; *) path="${path%/*}/$link" ;; esac
    else
      tail="/${path##*/}$tail"
      path=${path%/*}
      [ -n "$path" ] || path=/
    fi
  done
)

# Explicit destinations consumed independently of FM_HOME by Firstmate
# entrypoints and their delegated commands.
FM_TEST_HOME_PATH_KEYS=(
  FM_HOME FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE
  FM_PROJECTS_OVERRIDE STATE CONFIG DATA PROJECTS FM_WAKE_QUEUE FM_WAKE_QUEUE_LOCK
  FM_DIAGNOSTICS_HOME FM_PROCEVENT_CLAIM_ROOT FM_REMOTE_JOB_STATE_ROOT FM_NOTIFICATION_COMMAND_FILE
  FM_PUBLIC_FOLLOWUP_PRIMARY_HOME TASKS_AXI_FILE
)

fm_test_home_init() {  # <checkout> <private suite directory>
  local checkout=$1 scope key value path dir protected=${FM_TEST_PROTECTED_PATHS:-}
  scope=$(fm_test_physical_path "$2") || return 1
  (umask 077; mkdir -p "$scope") || return 1
  mkdir -p "$scope/home/"{state,config,data,projects} "$scope/tmp" "$scope/profile" || return 1
  for key in "${FM_TEST_HOME_PATH_KEYS[@]}"; do
    if [ "$key" = FM_HOME ]; then
      value=${FM_HOME:-${FM_ROOT_OVERRIDE:-${FM_ROOT:-}}}
    else
      value=${!key:-}
    fi
    # The code root can still be used as code, independently of FM_HOME.
    if [ "$key" != FM_ROOT_OVERRIDE ] && [ -n "$value" ]; then
      case "$value" in /*) ;; *) value="$PWD/$value" ;; esac
      path=$(fm_test_physical_path "$value") || return 1
      case "$path" in /|/dev/*) ;; *) protected="$protected$path"$'\n' ;; esac
    fi
    unset "$key"
  done
  path=$(fm_test_physical_path "$checkout") || return 1
  for dir in state config data projects; do
    protected="$protected$(fm_test_physical_path "$path/$dir")"$'\n'
  done
  export FM_TEST_PROTECTED_PATHS="$protected"
  export FM_TEST_CHECKOUT="$path" FM_TEST_HOME_VIOLATION="$scope/escape" FM_TEST_HOME_SCOPE="$scope"
  export FM_TEST_OPERATOR_PROFILE="${FM_TEST_OPERATOR_PROFILE:-${HOME:-}}"
  export FM_HOME="$scope/home" HOME="$scope/profile"
  export TMPDIR="$scope/tmp" TMP="$scope/tmp" TEMP="$scope/tmp" GOTMPDIR="$scope/tmp"
  export XDG_CONFIG_HOME="$HOME/.config" XDG_DATA_HOME="$HOME/.local/share" \
    XDG_STATE_HOME="$HOME/.local/state" XDG_CACHE_HOME="$HOME/.cache"
  # Native Codex spawn consults quota. Ordinary suites must never query the
  # operator's account, including when an inherited profile names it.
  export QUOTA_AXI_SNAPSHOT="$scope/quota.json"
  printf '%s\n' '{"schemaVersion":1,"providers":[]}' > "$QUOTA_AXI_SNAPSHOT" || return 1
  unset TASKS_AXI_BACKEND FM_BACKEND FM_ROOT FM_TASK_WORK FM_CLEANUP_TEMP_ROOTS \
    XDG_RUNTIME_DIR TMUX TMUX_PANE \
    HERDR_ENV HERDR_SESSION HERDR_PANE_ID HERDR_TAB_ID HERDR_WORKSPACE_ID HERDR_SOCKET_PATH
  export TMUX_TMPDIR="$scope/tmp"
  export FM_CLEANUP_AUTO=0
  fm_test_base_path "$scope" || return 1
  export BASH_ENV="$checkout/tests/fm-test-home.sh"
}

# Suites isolate PATH to FM_TEST_BASE_PATH, the system directories by default.
# A required tool installed elsewhere (a user prefix, Homebrew) is linked into
# one suite directory appended to that path, so such a host runs the suites
# with the same tools as a package-managed one, without exposing the rest of
# the caller's PATH.
fm_test_base_path() {  # <suite scope>
  local base=/usr/bin:/bin:/usr/sbin:/sbin tool found
  [ -z "${FM_TEST_BASE_PATH:-}" ] || return 0
  mkdir -p "$1/base-tools" || return 1
  for tool in jq git python3 perl; do
    PATH=$base command -v "$tool" >/dev/null 2>&1 && continue
    found=$(command -v "$tool" 2>/dev/null) || continue
    case "$found" in /*) ln -s "$found" "$1/base-tools/$tool" || return 1 ;; esac
  done
  export FM_TEST_BASE_PATH="$base:$1/base-tools"
}

fm_test_guard_home() {
  local home=${FM_HOME:-} key value path dir protected
  case "${0##*/}" in
    fm-test-run.sh|fm-test-remote.sh) return 0 ;;
  esac
  if [ -z "$home" ]; then
    case "$0" in
      */bin/fm-send.sh|bin/fm-send.sh) ;; # This entrypoint requires an explicit FM_HOME.
      */bin/fm-*.sh|bin/fm-*.sh)
        case "$0" in /*) home=${0%/bin/*} ;; *) home="$PWD/${0%bin/*}" ;; esac
        home=${FM_ROOT_OVERRIDE:-$home} ;;
    esac
  fi
  for key in "${FM_TEST_HOME_PATH_KEYS[@]}" HOME; do
    case "$key" in
      FM_HOME) value=$home ;;
      *) value=${!key:-} ;;
    esac
    [ -n "$value" ] || continue
    case "$value" in /*) ;; *) value="$PWD/$value" ;; esac
    # Most calls use absolute paths with no aliases. Walk their components
    # using shell tests so an ordinary test invocation needs no extra process.
    path=${value%/}
    case "$path/" in
      *'/./'*|*'/../'*|*'//'*) path=$(fm_test_physical_path "$value") || path=$value ;;
      *)
        dir=$path
        while [ -n "$dir" ]; do
          if [ -L "$dir" ]; then
            path=$(fm_test_physical_path "$value") || path=$value
            break
          fi
          dir=${dir%/*}
        done ;;
    esac
    case "$path" in "$FM_TEST_HOME_SCOPE"|"$FM_TEST_HOME_SCOPE"/*) continue ;; esac
    if [ "$key" = HOME ]; then
      [ "$path" = "$FM_TEST_OPERATOR_PROFILE" ] || continue
      protected=$path
    elif [ "$path" = "$FM_TEST_CHECKOUT" ]; then
      [ "$key" != FM_ROOT_OVERRIDE ] || continue # Code selection is allowed.
      protected=$path
    else
      protected=
      while IFS= read -r dir; do
        [ -n "$dir" ] || continue
        case "$path" in "$dir"|"$dir"/*) protected=$dir; break ;; esac
      done <<< "$FM_TEST_PROTECTED_PATHS"
    fi
    if [ -n "$protected" ]; then
      printf 'not ok - test home isolation: %s resolved to %s in %s\n' "$key" "$path" "$0" \
        >> "$FM_TEST_HOME_VIOLATION"
      printf 'test home isolation: refusing %s=%s\n' "$key" "$path" >&2
      exit 1
    fi
  done
}

# Bash opens this file at child startup, before running the entrypoint. A
# refused child cannot turn the run green by catching the nonzero exit.
if [ "${BASH_ENV:-}" = "${BASH_SOURCE[0]}" ] && [ -n "${FM_TEST_HOME_VIOLATION:-}" ]; then
  fm_test_guard_home
  # A simulated SSH login resolves the account after unsetting HOME. Preserve
  # a suite's explicit login fixture or supply a disposable account here.
  if [ "${0##*/}" = fm-remote-entrypoint.sh ] &&
    [ "${FM_FAKE_REMOTE_ENTRYPOINT:-}" = "$0" ] && ! declare -F cd >/dev/null; then
    # shellcheck source=tests/remote-account-helpers.sh
    . "$FM_TEST_CHECKOUT/tests/remote-account-helpers.sh" || exit 1
    fm_test_remote_login "$FM_TEST_HOME_SCOPE/profile" || exit 1
  fi
fi
