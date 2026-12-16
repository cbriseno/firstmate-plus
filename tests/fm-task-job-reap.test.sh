#!/usr/bin/env bash
# Regression: a task job runner is a subreaper on Linux. An orphaned
# descendant that exits while the job still runs must be reaped at once,
# not left defunct until the runner itself exits.
set -euo pipefail
# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
test_desktop_queue() {
  local world
  world=$(fm_test_tmproot fm-job-admission)
  python3 -IB - "$ROOT/bin" "$world" <<'PY' || fail "ordinary jobs started before their owner's admission"
import fcntl, json, os, runpy, sys
from pathlib import Path
from unittest.mock import patch

tools, home = map(Path, sys.argv[1:])
state = home / 'state'
config = home / 'config'
pool = home / 'pool'
for p in (config, pool / 'units', state):
    p.mkdir(parents=True)
sys.path.insert(0, str(tools))
os.environ.update(FM_GOVERNOR_DIR=str(pool), FM_CONFIG_OVERRIDE=str(config), FM_HOME=str(home),
                  FM_USAGE_PROFILE='occasional', FM_DIAGNOSTICS='0')
os.environ.pop('FM_WORKER_PROCESS_SCOPE', None)
dispatch = runpy.run_path(str(tools / 'fm-task-job.py'))['dispatch']
flag = config / 'desktop-reserve'
flag.write_text('half\n')

def submit(task, name, kind='worker'):
    path = state / (task + '.jobs') / (name + '.json')
    path.parent.mkdir(exist_ok=True)
    (state / (task + '.meta')).touch()
    path.write_text(json.dumps(dict(state='pending',kind=kind)))
    return path

def batch():
    with patch('subprocess.Popen') as start:
        dispatch(state)
        return [Path(call.args[0][-1]) for call in start.call_args_list]

jobs = [submit('source', f'cohort-{n:02d}') for n in range(13)]
for i, job in enumerate(jobs):
    os.utime(job, (1000+i, 1000+i))
first = batch()
assert first == [jobs[0]], first
assert not batch(), "a replacement watcher overtook the starting job"
held = (pool / 'units/job-first.lock').open('a')
fcntl.flock(held, fcntl.LOCK_EX)
ticket = pool / 'units/job-first.json'
def record(status, owner_root=state):
    ticket.write_text(json.dumps(dict(id='job-first',kind='job',owner='source',
                                      owner_state=str(owner_root),state=status,holder=os.getpid())))

record('queued')
jobs[0].write_text(json.dumps(dict(state='running',kind='worker',pid=os.getpid())))
peer = submit('other','urgent')
life = submit('source','return','lifecycle')
retry = submit('source','retry','autodispatch')
assert set(batch()) == {peer, life, retry}
assert not batch()
assert all(json.loads(job.read_text())['state']=='pending' for job in jobs[1:])
record('active')
assert batch() == [jobs[1]]
jobs[1].write_text(json.dumps(dict(state='done',kind='worker',exit_code=0)))
record('queued',home / 'other-state')
assert batch() == [jobs[2]]
jobs[2].write_text(json.dumps(dict(state='done',kind='worker',exit_code=0)))
record('queued')
held.close()
assert batch() == [jobs[3]]
flag.unlink()
assert set(batch()) == set(jobs[4:])
flag.write_text('one\n')
os.environ['FM_USAGE_PROFILE']='off'
off = {submit('off','first'),submit('off','second')}
assert set(batch()) == off
os.environ['FM_USAGE_PROFILE']='occasional'
paused = [submit('parked', label) for label in ('old', 'new')]
receipt = state / 'parked.parked'
receipt.write_text('park_keep_jobs=0\n')
assert not batch()
assert all(json.loads(job.read_text())['state']=='pending' for job in paused)
receipt.unlink()
assert len(batch()) == 1
PY
  pass 'a reserved desktop queues one holder per waiting owner and keeps lifecycle, retries and other homes independent'
}

test_settled_job_reads() {
  local base
  base=$(fm_test_tmproot fm-settled-jobs)
  python3 -IB - "$ROOT/bin" "$base" <<'PY' || fail 'settled job reuse hid work or reread history'
import json
import os
from pathlib import Path
import runpy
import sys
from unittest.mock import patch

tools, home = map(Path, sys.argv[1:])
state = home / 'state'
folder = state / 'source.jobs'
folder.mkdir(parents=True)
(state / 'source.meta').touch()
(state / 'source.parked').write_text('park_keep_jobs=0\n')
os.environ.update(FM_DIAGNOSTICS='0', FM_USAGE_PROFILE='off', FM_CONFIG_OVERRIDE=str(home / 'config'))
os.environ.pop('FM_WORKER_PROCESS_SCOPE', None)
sys.path.insert(0, str(tools))
dispatch = runpy.run_path(str(tools / 'fm-task-job.py'))['dispatch']
reads = []

def opened(event, args):
    if event == 'open' and isinstance(args[0], str) and args[1] in ('r', 'rb'):
        path = Path(args[0])
        if path.parent == folder and path.suffix == '.json':
            reads.append(path.name)

sys.addaudithook(opened)

def submit(name, phase):
    path = folder / (name + '.json')
    path.write_text(json.dumps(dict(state=phase, argv=['private marker'])))
    return path

def check(expected):
    reads.clear()
    with patch('subprocess.Popen') as launch:
        dispatch(state)
    started = sorted(Path(c.args[0][-1]).name for c in launch.call_args_list)
    assert started == sorted(expected), started
    return set(reads)

for n in range(37):
    submit(str(n), ('done', 'failed', 'stopped')[n % 3])
pending = submit('waiting', 'pending')
assert len(check([])) == 38
warm = check([])
assert warm == {pending.name}, f'reopened {len(warm)} records after a settled pass'
# An in-place rewrite of equal length with a restored mtime still changes ctime.
job = folder / '2.json'
old = job.stat()
submit('2', 'pending')
os.utime(job, ns=(old.st_atime_ns, old.st_mtime_ns))
assert '2.json' in check([])
# A replacement at an existing path and a new job both need immediate dispatch.
submit('new', 'pending').replace(folder / '3.json')
submit('fresh', 'pending')
(state / 'source.parked').unlink()
check(['waiting.json','2.json','3.json','fresh.json'])
check([])
cache = state / '.task-job-terminal-v1'
assert b'private marker' not in cache.read_bytes()
assert cache.stat().st_size <= 65536
stamp = cache.stat().st_mtime_ns
check([])
assert cache.stat().st_mtime_ns == stamp, "idle poll rewrote the index"
os.utime(cache, (1, 1))
assert len(check([])) >= 37
cache.write_bytes(b'unreadable cache')
assert len(check([])) >= 37
cache.unlink()
sentinel = home / 'unrelated'
sentinel.write_bytes(b'unchanged')
cache.symlink_to(sentinel)
assert len(check([])) >= 37 and cache.is_symlink() and sentinel.read_bytes() == b'unchanged'
cache.unlink()
# A terminal cache cannot hold a retired directory in place.
(state / 'source.meta').unlink()
check([])
assert not folder.exists()
print('ok - only a pending job reopened, replacements and same-size rewrites were admitted, no retired copy was pinned')
PY
}

test_settled_job_reads
if [ "${FM_TEST_ONLY:-}" = settled-jobs ]; then exit 0; fi
test_desktop_queue
if [ "${FM_TEST_ONLY:-}" = desktop-queue ]; then exit 0; fi
[ "$(uname -s)" = Linux ] || { printf 'SKIP: subreaper reaping is Linux-only\n'; exit 0; }
STATE=$(fm_test_tmproot fm-task-job-reap)/state
mkdir -p "$STATE/reap.jobs"
: > "$STATE/reap.meta"
job="$STATE/reap.jobs/orphans.json"
scope=0123456789abcdef0123456789abcdef
jq -n --arg cwd "$STATE" --arg scope "$scope" \
  '{kind:"worker",state:"starting",scope:$scope,cwd:$cwd,env:{},
    argv:["sh","-c","(sleep 0.2 &); (sleep 0.2 &); (sleep 0.2 &); exec sleep 3"]}' > "$job"
FM_TASK_JOB_SCOPE=$scope FM_WORKER_NICE=0 python3 "$ROOT/bin/fm-task-job.py" --run "$job" &
runner=$!
sleep 1.5
# shellcheck disable=SC2009 # ps reports each child's run state; pgrep cannot.
defunct=$(ps -o stat= --ppid "$runner" 2>/dev/null | grep -c '^Z' || true)
wait "$runner"
[ "$defunct" -eq 0 ] || fail "the job runner left $defunct orphaned descendants defunct"
[ "$(jq -r '.state' "$job")" = 'done' ] || fail "the job did not finish as done: $(cat "$job")"
pass 'a task job runner reaps orphaned descendants while its job runs'
