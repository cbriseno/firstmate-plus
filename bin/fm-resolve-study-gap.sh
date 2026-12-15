#!/usr/bin/env bash
# Usage: fm-resolve-study-gap.sh OWNER SCOUT REQUIREMENT --evidence TEXT
# REQUIREMENT is the number in the scout's original brief. Supply evidence
# for that exact gap after verifying the owner's fulfilled requirement.
# This only records a resolution in the owner's acceptance.json. It never
# changes task state, fulfils a requirement, or overwrites an existing proof.
set -eu
usage() { sed -n '2,/^set -eu/p' "$0" | sed '$d;s/^# *//'; }
case "${1:-}" in --help|-h) usage; exit 0 ;; esac
if [ "$#" != 5 ] || [ "$4" != --evidence ] || [ "$1" = "$2" ] ||
   ! [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ && "$2" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ && "$3" =~ ^[1-9][0-9]*$ ]]; then
  usage >&2
  exit 2
fi
here=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
export FM_HOME=${FM_HOME:-${FM_ROOT_OVERRIDE:-${here%/*}}}
export FM_DATA_OVERRIDE=${FM_DATA_OVERRIDE:-$FM_HOME/data}
# shellcheck source=bin/fm-gate-refuse-lib.sh
. "$here/fm-gate-refuse-lib.sh"
fm_refuse_if_gate_agent
for task in "$1" "$2"; do
  folder=$FM_DATA_OVERRIDE/$task
  for file in "$folder/brief.md" "$folder/acceptance.json"; do
    if [ -L "$folder" ] || [ -L "$file" ] || [ ! -f "$file" ]; then
      echo "study gap resolution requires local brief and acceptance records for $task" >&2
      exit 1
    fi
  done
done
# Serialize with normal acceptance installation and backlog closure. The
# shared gate rechecks the child's own numbered text and the unique owner link.
# shellcheck disable=SC2016 # The locked child receives the arguments verbatim.
exec python3 -B "$here/fm_work_lock.py" "$FM_DATA_OVERRIDE" bash -c '
  set -eu
  . "$1/fm-tasks-axi-lib.sh"
  . "$1/fm-backlog-transition-lib.sh"
  . "$1/fm-dod-lib.sh"
  if ! fm_backlog_row_probe "$FM_DATA_OVERRIDE" "$3" || [ "$FM_BACKLOG_ROW_KIND" != scout ]; then
    echo "cannot verify scout $3 in this backlog" >&2
    exit 1
  fi
  folder=$FM_DATA_OVERRIDE/$3
  _fm_dod_requirements "$folder/brief.md" "$folder/acceptance.json" scout "$2" "$4" "$5"
' _ "$here" "$1" "$2" "$3" "$5"
