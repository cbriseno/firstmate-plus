#!/usr/bin/env bash
# Source only in a fake SSH process. The remote entrypoint unsets HOME
# before resolving the login directory, so a HOME override alone cannot
# isolate the worker. Keep the suite's normal startup guard in place.
fm_test_remote_login() {
  [ -d "$1" ] && [ ! -L "$1" ] || return 1
  FM_TEST_REMOTE_ACCOUNT=$(builtin cd -P -- "$1" && pwd -P) || return 1
  [ -n "$FM_TEST_REMOTE_ACCOUNT" ] && [ "$FM_TEST_REMOTE_ACCOUNT" != "${FM_TEST_OPERATOR_PROFILE:-}" ] || return 1
  export FM_TEST_REMOTE_ACCOUNT
  # shellcheck disable=SC2329 # Exported only to the simulated SSH session.
  cd() {
    if [ "${0##*/}" = fm-remote-entrypoint.sh ] && [ -z "${HOME+x}" ] &&
      [ "$#" -eq 1 ] && [ "$1" = ~ ]; then
      builtin cd -- "$FM_TEST_REMOTE_ACCOUNT" || return 1
    else
      builtin cd "$@" || return 1
    fi
  }
  export -f cd
}
