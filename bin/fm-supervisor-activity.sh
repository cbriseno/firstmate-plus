#!/usr/bin/env bash
# Explicit, bounded supervisor declaration, not a model/process heartbeat.
# Usage: FM_HOME=/absolute/home bash bin/fm-supervisor-activity.sh [--json]
#        FM_HOME=/absolute/home bash bin/fm-supervisor-activity.sh
#          --state coordinating|waiting|idle --summary TEXT [--ttl 300] [--json]
# Declare a material coordination milestone or a change of state once.
# Reads and repeats of the same state and summary never refresh the declaration,
# even when the caller changes the TTL. After TTL (1..900 seconds), state is unknown;
# the last declaration, source, instant and age remain visible as stale evidence.
# Writes state/supervisor-activity.json atomically. No wake, daemon or lifecycle
# change; no pid/spinner/lock is accepted as evidence of current model execution.
set -eu
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec python3 "$SCRIPT_DIR/fm_delivery.py" activity "$@"
