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

test_parked_dispatch_and_runner_failure() (
  local state dir wait first output count
  dir=$(fm_test_tmproot fm-job-handoff)
  state="$dir/state"
  mkdir -p "$state" "$dir/transient"
  export FM_HOME="$dir" FM_CONFIG_OVERRIDE="$dir/config" FM_DIAGNOSTICS=0
  unset FM_WORKER_PROCESS_SCOPE
  printf 'kind=ship\n' > "$state/first.meta"
  printf 'kind=ship\n' > "$state/second.meta"
  printf 'kind=ship\n' > "$state/third.meta"
  printf 'park_phase=parked\npark_keep_jobs=0\n' > "$state/second.parked"
  first="$ROOT/bin/fm-task-job.py"
  python3 "$first" "$state" first build sh -c "echo one >> \"\$1\"" _ "$dir/first.log"
  python3 "$first" "$state" second check sh -c "echo two >> \"\$1\"" _ "$dir/second.log"
  (cd "$dir/transient" && python3 "$first" "$state" third invalid true) || fail 'could not queue start-failure fixture'
  rmdir "$dir/transient"
  python3 "$first" --dispatch "$state" || fail 'cannot start dispatch'
  for ((count=0; count<300; count++)); do
    if jq -e '.state == "done" and .exit_code == 0' "$state/first.jobs/build.json" >/dev/null &&
      jq -e '.state == "failed" and (.error|length) > 0' "$state/third.jobs/invalid.json" >/dev/null; then break; fi
    sleep 0.1
  done
  [ "$count" -lt 300 ] || fail 'the successful job and runner failure did not settle'
  wait='paused: [wait-job=check] verify'
  python3 "$first" --observe "$state" second <<< "$wait" |
    jq -e '.items[0] | .state == "pending" and .pending_reason == "worker-parked" and .waited' >/dev/null ||
    fail 'the held job was not pending'
  [ ! -e "$dir/second.log" ] && [ ! -e "$state/second.jobs/check.log" ] || fail 'the held command ran'
  output=$(python3 "$ROOT/bin/fm-pause-job.py" --result "$state" third 'paused: [wait-job=invalid]') ||
    fail 'the runner failure was not reported'
  assert_contains "$output" 'Job invalid failed before an exit code was recorded' 'runner failure looked like a pass'
  if python3 "$ROOT/bin/fm-pause-job.py" --result "$state" second "$wait"; then fail 'an unrelated job released the wait'; fi
  rm "$state/second.parked"
  python3 "$first" --dispatch "$state"
  python3 "$first" --dispatch "$state"
  for ((count=0; count<300; count++)); do
    if jq -e '.state == "done" and .exit_code == 0' "$state/second.jobs/check.json" >/dev/null; then break; fi
    sleep 0.1
  done
  [ "$count" -lt 300 ] || fail 'the released job did not settle'
  assert_equals 'Job check passed (exit 0).' "$(python3 "$ROOT/bin/fm-pause-job.py" --result "$state" second "$wait")" 'wrong completion'
  assert_equals one "$(cat "$dir/first.log")" 'the first job did not run exactly once'
  assert_equals two "$(cat "$dir/second.log")" 'the second job did not run exactly once'
  pass 'two queued jobs run once across a park and a runner-start failure stays distinct from success'
)

test_wait_for_result_publication() (
  local home
  home=$(fm_test_tmproot fm-job-draining)
  python3 -IB - "$ROOT/bin" "$home" <<'PY' || fail 'worker woke between child exit and result publication'
import json, os, runpy, subprocess, sys, time
from pathlib import Path

tools, home = map(Path, sys.argv[1:])
job, waiter = tools / 'fm-task-job.py', tools / 'fm-pause-job.py'
check = runpy.run_path(str(waiter))
live = check['live']
state = home / 'state'
state.mkdir()
(state / 'task.meta').write_text('kind=ship\n')
path = state / 'task.jobs' / 'report.json'
hold = 'paused: [wait-job=report] verify the report'
env = dict(os.environ, FM_DIAGNOSTICS='0')
env.pop('FM_WORKER_PROCESS_SCOPE', None)
command = '(i=0; while [ ! -f release ] && [ "$i" -lt 300 ]; do sleep 0.1; i=$((i+1)); done; echo flushed) & exit 0'
runner = [sys.executable, str(job)]
subprocess.run(runner + [str(state), 'task', 'report', 'sh', '-c', command], env=env, cwd=home, check=True)
subprocess.run(runner + ['--dispatch', str(state)], env=env, cwd=home, check=True)
try:
    for _ in range(150):
        record = json.loads(path.read_text())
        if record['state'] == 'running' and not live(record['pid']):
            break
        time.sleep(0.1)
    else:
        raise AssertionError('never reached the log-filter window')
    assert check['check'](state, 'task', hold) == 1
    result = subprocess.run([sys.executable, str(waiter), '--result', str(state), 'task', hold], capture_output=True)
    assert result.returncode == 1 and not result.stdout, result
    assert runpy.run_path(str(job))['observe'](state, 'task', hold)['items'][0]['state'] == 'finishing'
finally:
    (home / 'release').touch()
for _ in range(150):
    record = json.loads(path.read_text())
    if record['state'] == 'done':
        break
    time.sleep(0.1)
assert record['exit_code'] == 0 and 'flushed' in path.with_suffix('.log').read_text()
assert check['check'](state, 'task', hold) == 0
print('ok - pending output keeps the exact job wait until a terminal record is published')
PY
)

test_log_capture() {
  local base
  base=$(fm_test_tmproot fm-job-log-capture)
  python3 -IB - "$ROOT/bin" "$base" <<'PY' || fail 'job log capture lost, leaked or kept output in state'
import gzip
import hashlib
import json
import os
from pathlib import Path
import runpy
import secrets
import subprocess
import sys
import time
from unittest.mock import patch

tools, home = map(Path, sys.argv[1:])
state, data = home / 'state', home / 'data'
state.mkdir(parents=True)
data.mkdir()
env = {k: v for k, v in os.environ.items() if k != 'FM_WORKER_PROCESS_SCOPE'}
env.update(FM_DIAGNOSTICS='0', FM_USAGE_PROFILE='off', FM_WORKER_NICE='0', FM_DATA_OVERRIDE=str(data),
           FM_CONFIG_OVERRIDE=str(home / 'config'))
# More than 64 KiB, with a labeled credential in the middle.
BIG = 'seq 1 9000; echo "api_key=sample-not-real"; seq 9001 18000'

def run(task, name, script, brief=True):
    (state / (task + '.meta')).touch()
    if brief:
        (data / task).mkdir(exist_ok=True)
        (data / task / 'brief.md').write_text('brief\n')
    folder = state / (task + '.jobs')
    folder.mkdir(exist_ok=True)
    job = folder / (name + '.json')
    scope = secrets.token_hex(16)
    job.write_text(json.dumps(dict(kind='worker', state='starting', scope=scope, cwd=str(home),
                                   env={}, argv=['sh', '-c', script])))
    subprocess.run([sys.executable, str(tools / 'fm-task-job.py'), '--run', str(job)],
                   env=dict(env, FM_TASK_JOB_SCOPE=scope), check=True, timeout=120)
    return json.loads(job.read_text()), job.with_suffix('.log')

def leftovers(*folders):
    return [p.name for f in folders if f.is_dir() for p in f.iterdir() if p.name.startswith('.')]

expected = b''.join(b'%d\n' % n for n in range(1, 9001)) + b'[REDACTED credential line]\n' \
    + b''.join(b'%d\n' % n for n in range(9001, 18001))

# A large successful job leaves a bounded tail and a verified cold copy.
exclusive = runpy.run_path(str(tools / 'fm-task-job.py'))['log_exclusively_held']
with patch.object(sys, 'platform', 'darwin'), patch.object(subprocess, 'run') as probe:
    ours = f'p{os.getpid()}\nf19\n'.encode()
    probe.return_value = subprocess.CompletedProcess([], 0, ours, b'')
    assert exclusive(state / 'sample.log', 19)
    for other in (b'', ours + b'p45678\nf3\n', ours + b'f21\n'):
        probe.return_value = subprocess.CompletedProcess([], 0, other, b'')
        assert not exclusive(state / 'sample.log', 19)
    probe.side_effect = FileNotFoundError
    assert not exclusive(state / 'sample.log', 19)
record, log = run('ship', 'build', BIG)
ref = record['log_archive']
archive = Path(ref['path'])
assert record['state'] == 'done' and record['exit_code'] == 0, record
assert archive.parent == (data / 'ship' / 'job-logs').resolve() or archive.parent == data / 'ship' / 'job-logs', ref
full = gzip.decompress(archive.read_bytes())
assert full == expected and ref['bytes'] == len(full), 'archive differs from the redacted stream'
assert ref['sha256'] == hashlib.sha256(full).hexdigest() and ref['stored_bytes'] < len(full) // 2, ref
text = log.read_bytes()
header, _, tail = text.partition(b'\n')
print(f"Job log bytes: original={len(full)} state={len(text)} archive={ref['stored_bytes']}")
assert len(text) + ref['stored_bytes'] < len(full), 'archiving increased total storage'
assert len(text) <= 8192 + 512 and str(archive).encode() in header and ref['sha256'].encode() in header, header
assert tail.endswith(b'17999\n18000\n') and full.endswith(tail) and tail.startswith(b'1'), tail[:40]
assert b'sample-not-real' not in full + text
assert not leftovers(state / 'ship.jobs', archive.parent), 'temporary copies remained'

# A failed job, a small log, and a task without its own brief keep everything in place.
for task, name, script, brief in (('ship', 'red', BIG + '; exit 3', True),
                                   ('ship', 'small', 'seq 1 10', True),
                                   ('scout', 'nobrief', BIG, False)):
    record, log = run(task, name, script, brief)
    assert 'log_archive' not in record and log.read_bytes().endswith(b'18000\n' if name != 'small' else b'10\n'), name
    if name != 'small':
        assert log.read_bytes() == expected, name
assert not (data / 'scout').exists(), 'a missing task record was created'
assert sorted(p.name for p in (data / 'ship' / 'job-logs').iterdir()) == [archive.name]

# A reconstructed registration cannot overwrite a prior capture.
historical = state / 'ship.jobs' / 'preserved.log'
historical.write_bytes(b'earlier result\n')
record, log = run('ship', 'preserved', 'echo unexpected')
assert record['state'] == 'failed' and log.read_bytes() == b'earlier result\n'

# A saturated archive never costs a second full copy or retires evidence.
limited = data / 'limited' / 'job-logs'
limited.mkdir(parents=True)
with (limited / 'prior.log.gz').open('wb') as prior:
    prior.truncate(32 << 20)
record, log = run('limited', 'budget', BIG)
assert 'log_archive' not in record and log.read_bytes() == expected
assert [p.name for p in limited.iterdir()] == ['prior.log.gz']

# A redirected cold area is refused and its target is untouched.
outside = home / 'outside'
outside.mkdir()
(data / 'host').mkdir()
(data / 'host' / 'job-logs').symlink_to(outside)
(data / 'host' / 'brief.md').write_text('brief\n')
record, log = run('host', 'linked', BIG)
assert 'log_archive' not in record and log.read_bytes() == expected and not list(outside.iterdir())

# A read-only cold area keeps the original log.
if os.getuid() != 0:
    locked = data / 'locked'
    (locked / 'job-logs').mkdir(parents=True)
    (locked / 'brief.md').write_text('brief\n')
    (locked / 'job-logs').chmod(0o500)
    try:
        record, log = run('locked', 'ro', BIG)
    finally:
        (locked / 'job-logs').chmod(0o700)
    assert 'log_archive' not in record and log.read_bytes() == expected and not list((locked / 'job-logs').iterdir())

# A descendant that still holds the log by path keeps it whole (Linux subreaper).
if sys.platform.startswith('linux'):
    late = state / 'ship.jobs' / 'late.log'
    record, log = run('ship', 'late', BIG + f'; (exec >/dev/null 2>&1; sleep 1; echo late >> "{late}") &')
    assert 'log_archive' not in record, record
    for _ in range(100):
        if log.read_bytes().endswith(b'late\n'):
            break
        time.sleep(0.1)
    assert log.read_bytes() == expected + b'late\n', 'an active log was replaced'
print('ok - oversized successful logs moved to a verified cold copy; failed, small, unowned, redirected, read-only and active logs stayed whole')
PY
}

if [ "${FM_TEST_ONLY:-}" = job-handoff ]; then
  test_parked_dispatch_and_runner_failure
  test_wait_for_result_publication
  exit 0
fi
if [ "${FM_TEST_ONLY:-}" = log-capture ]; then test_log_capture; exit 0; fi
test_settled_job_reads
if [ "${FM_TEST_ONLY:-}" = settled-jobs ]; then exit 0; fi
test_desktop_queue
if [ "${FM_TEST_ONLY:-}" = desktop-queue ]; then exit 0; fi
test_parked_dispatch_and_runner_failure
test_wait_for_result_publication
test_log_capture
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
