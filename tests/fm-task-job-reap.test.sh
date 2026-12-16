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
