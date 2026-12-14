#!/usr/bin/env bash
# A paused worker resumes when its named durable job ends, disappears, or dies.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
tmp=$(fm_test_tmproot pause-job)
mkdir -p "$tmp/task.jobs"
sleep 120 &
pid=$!
trap 'kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fm_test_cleanup' EXIT
printf '{"state":"pending"}\n' > "$tmp/task.jobs/build.json"
python3 - "$tmp/task.jobs/build.json" <<'PY'
import os
import sys
import time

old = time.time() - 120
os.utime(sys.argv[1], (old, old))
PY
for stamp in 1 2; do
  rc=0
  python3 "$ROOT/bin/fm-pause-job.py" "$tmp" task "paused [at=$stamp]: [wait-job=build] build" || rc=$?
  assert_equals 1 "$rc" 'redeclaring an old pending job reported completion'
done
printf '{"state":"running","pid":%s}\n' "$pid" > "$tmp/task.jobs/build.json"
touch "$tmp/task.meta"
printf '%s\n' 'paused [at=1]: [wait-job=build] [wait-job=second] work' > "$tmp/task.status"
batch() {
  python3 "$ROOT/bin/fm-pause-job.py" --running "$tmp"
}
[ -z "$(batch)" ] || fail 'a missing job was certified as running'
cp "$tmp/task.jobs/build.json" "$tmp/task.jobs/second.json"
assert_equals "task"$'\t'"$(cat "$tmp/task.status")" "$(batch)" 'the batch lost a running wait'
printf '%s\n' 'paused [at=2]: [wait-job=second] [wait-pid=1]' > "$tmp/task.status"
[ -z "$(batch)" ] || fail 'a PID wait skipped its ownership check'
printf '%s\n' 'paused [at=3]: [wait-job=build]' > "$tmp/task.status"
printf 'working: changed\n' >> "$tmp/task.status"
[ -z "$(batch)" ] || fail 'a superseded declaration survived the batch'
printf '%s\n' 'paused [at=4]: [wait-job=build]' >> "$tmp/task.status"
assert_equals "task"$'\tpaused [at=4]: [wait-job=build]' "$(batch)" 'the batch reused an old declaration'
python3 -B - "$ROOT/bin/fm-pause-job.py" "$pid" <<'PY'
from pathlib import Path
import runpy
import subprocess
import sys
from unittest.mock import patch

live = runpy.run_path(sys.argv[1])["live"]
pid = int(sys.argv[2])
with patch.object(sys, "platform", "linux"), patch.object(subprocess, "run", side_effect=AssertionError):
    with patch.object(Path, "read_bytes", return_value=b"1 (parent) name) Z 1"):
        assert not live(pid)
    with patch.object(Path, "read_bytes", return_value=b"1 (parent) name) S 1"):
        assert live(pid)
with patch.object(Path, "read_bytes", side_effect=OSError), patch.object(
        subprocess, "run", wraps=subprocess.run) as probe:
    assert live(pid)
    probe.assert_called_once()
with patch.object(sys, "platform", "darwin"), patch.object(Path, "read_bytes", side_effect=AssertionError):
    assert live(pid)
PY
python3 "$ROOT/bin/fm-pause-job.py" "$tmp" task 'paused [at=1]: [wait-job=build] build' && fail 'live job was considered finished'
python3 "$ROOT/bin/fm-pause-job.py" "$tmp" task "paused [wait-pid=$pid]: build" && fail 'live process was considered finished'
kill "$pid"
wait "$pid" 2>/dev/null || true
[ -z "$(batch)" ] || fail 'a dead job was certified as running'
python3 "$ROOT/bin/fm-pause-job.py" "$tmp" task 'paused [at=1]: [wait-job=build] build' || fail 'dead job was not detected'
python3 "$ROOT/bin/fm-pause-job.py" "$tmp" task "paused [wait-pid=$pid]: build" || fail 'dead process was not detected'
printf '{"state":"done"}\n' > "$tmp/task.jobs/build.json"
python3 "$ROOT/bin/fm-pause-job.py" "$tmp" task 'paused [at=1]: [wait-job=build] build' || fail 'completed job was not detected'
python3 "$ROOT/bin/fm-pause-job.py" "$tmp" task 'paused [at=1]: [wait-job=missing] build' || fail 'missing job was not detected'
python3 "$ROOT/bin/fm-pause-job.py" "$tmp" task 'paused [at=1]: waiting for build' || fail 'legacy named job was not detected'
rc=0
python3 "$ROOT/bin/fm-pause-job.py" "$tmp" task 'paused [at=1]: waiting' || rc=$?
[ "$rc" = 2 ] || fail 'unstructured legacy wait was not identified'
pass 'paused durable job liveness'
