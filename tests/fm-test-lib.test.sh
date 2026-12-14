#!/usr/bin/env bash
# tests/lib.sh detaches every suite from the live home a worker pane exports:
# a fixture that sets only FM_HOME must not reach that home's state, data,
# config or task scratch through inherited overrides.
set -u
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
leaked=$(FM_STATE_OVERRIDE=/live/state FM_DATA_OVERRIDE=/live/data FM_CONFIG_OVERRIDE=/live/config \
  FM_TASK_INBOX=/live/state/task.inbox FM_TASK_WORK=/live/data/task/work FM_WORKER_PROCESS_SCOPE=/live/state/task:gen \
  bash -c '. "$1/lib.sh"; env' _ "$here" | grep -E '^FM_(STATE_OVERRIDE|DATA_OVERRIDE|CONFIG_OVERRIDE|TASK_INBOX|TASK_WORK|WORKER_PROCESS_SCOPE)=' || :)
# shellcheck source=tests/lib.sh
. "$here/lib.sh"
[ -z "$leaked" ] || fail "tests/lib.sh kept live-home overrides from the worker pane: $leaked"
pass 'tests/lib.sh clears the live-home overrides a worker pane exports'
