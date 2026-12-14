#!/usr/bin/env bash
# The work snapshot reads a completion time from both receipt shapes: a ledger
# receipt that carries its own value, and a local close projected by
# fm_delivery.completion_receipt as {result, delivered_time}. One local close
# in the second shape used to fail the whole snapshot with KeyError 'value'.
set -euo pipefail
# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
python3 -I - "$ROOT/bin" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import fm_work
ledger = {'kind': 'delivered', 'value': '2026-12-05T17:05:18Z', 'precision': 'second', 'source': 'backlog.owner.done'}
assert fm_work.receipt_time(ledger)['value'] == '2026-12-05T17:05:18Z', 'a ledger receipt lost its time'
delivered = {'value': '2026-12-06T10:00:00Z', 'precision': 'second', 'source': 'backlog.owner.done'}
assert fm_work.receipt_time({'result': 'ok', 'delivered_time': delivered}) == delivered, 'a projected close lost its time'
assert fm_work.receipt_time({'result': 'ok'}) is None, 'a close without a time must fall back to the backlog'
assert fm_work.receipt_time({}) is None and fm_work.receipt_time(None) is None, 'an empty receipt must fall back'
PY
pass "the work snapshot reads completion times from ledger and projected receipts"
