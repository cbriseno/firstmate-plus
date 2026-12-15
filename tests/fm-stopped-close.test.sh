#!/usr/bin/env bash
# Automatic close interruption, custody and legacy stopped-shell recovery.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
home=$(fm_test_tmproot fm-completion-birth)
mkdir -p "$home/state" "$home/data" "$home/config"
FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash -s -- "$ROOT/bin/fm-watch.sh" <<'SH'
. "$1"
set -eu
watcher_stage_start() { :; }
worker_completion_health() { :; }
worker_completion_rested() { return 0; }
worker_completion_run() { printf 'visited\n' >> "$STATE/visits"; }
sleep 120 &
occupant=$!
trap 'kill "$occupant" 2>/dev/null || :; wait "$occupant" 2>/dev/null || :' EXIT
lock="$STATE/.watch-worker-completion.lock"
mkdir "$lock"
printf '%s\n' "$occupant" > "$lock/pid"
fm_lock_process_birth "$occupant"
WORKER_COMPLETION_PID=$occupant
WORKER_COMPLETION_BIRTH=$FM_LOCK_PROCESS_BIRTH
printf '%s\n' "$WORKER_COMPLETION_BIRTH" > "$lock/pid-birth.$occupant"
pause_operation_running "$lock" || exit 1
worker_completion_start
[ ! -e "$STATE/visits" ]
case "$WORKER_COMPLETION_BIRTH" in
  linux:*) WORKER_COMPLETION_BIRTH="${WORKER_COMPLETION_BIRTH%:*}:0" ;;
  ps:*) WORKER_COMPLETION_BIRTH='ps:Mon Jan 1 00:00:00 2001' ;;
  *) exit 1 ;;
esac
printf '%s\n' "$WORKER_COMPLETION_BIRTH" > "$lock/pid-birth.$occupant"
if pause_operation_running "$lock"; then exit 1; fi
worker_completion_start
[ "$WORKER_COMPLETION_PID" != "$occupant" ]
wait "$WORKER_COMPLETION_PID"
[ "$(cat "$STATE/visits")" = visited ] && kill -0 "$occupant"
SH
pass 'a reused PID cannot block the watcher before the normal exclusive close acquisition'
python3 -IB - "$ROOT/bin" <<'PY'
from pathlib import Path
from unittest.mock import patch
import fcntl, os, runpy, shutil, signal, subprocess, sys, tempfile, time

scripts = Path(sys.argv[1])
sys.path.insert(0, str(scripts))
import fm_codex_process as process

with tempfile.TemporaryDirectory(prefix='fm-stopped-close-') as directory:
    home = Path(directory).resolve()
    state, bin_dir = home / 'state', home / 'bin'
    state.mkdir()
    bin_dir.mkdir()
    for name in ('fm-watch-close.py', 'fm-cleanup-pressure.py', 'fm_codex_process.py'):
        shutil.copy(scripts / name, bin_dir / name)
    owner, watch = state / '.watch-worker-completion.lock', state / '.watch.lock'
    for path in (owner, watch):
        path.mkdir()
        (path / 'pid').write_text(f'{os.getpid()}\n')
    script = bin_dir / 'fm-teardown.sh'
    script.write_text('''#!/usr/bin/env bash
set -eu
echo "$$" >> attempts
if [ ! -e finish ]; then
  read -r _ < allow
  kill -STOP "$$"
  touch resumed
fi
echo "$1" >> finished
''')
    os.mkfifo(home / 'allow')
    saved = {state/'task.meta': b'kind=scout\nspawn_gen=g1\n', state/'task.status': b'done: queued\n',
             home/'work': b'not yet committed\n', state/'.wake-queue': b'1\t2\tcheck\tkey\twaiting\n'}
    for p, b in saved.items():
        p.write_bytes(b)
    env = dict(os.environ, FM_STATE_OVERRIDE=str(state), FM_HOME=str(home))
    supervisor = [sys.executable, '-B', str(bin_dir/'fm-watch-close.py')]
    pid = str(os.getpid())
    close = supervisor + [pid, pid, '50', '1', 'task', '--watcher-close', pid, 'identity', 'g1']
    def invoke(args):
        return subprocess.run(args, cwd=home, env=env, capture_output=True, timeout=25)
    def wait(predicate):
        until = time.monotonic()+20
        while time.monotonic()<until:
            if predicate():
                return
            time.sleep(0.05)
        raise AssertionError('test child did not reach its rendezvous')
    runner = subprocess.Popen(close, env=env, cwd=home)
    try:
        wait(lambda: (home/'attempts').is_file() and (home/'attempts').stat().st_size)
        assert invoke(close).returncode == 75, 'overlapping teardown'
        assert len((home/'attempts').read_text().splitlines()) == 1
        with (home/'allow').open('w') as writer:
            writer.write('stop\n')
        assert runner.wait(timeout=25) == 124
        assert 'teardown stopped' in (state/'.watch-worker-close.interrupted').read_text()
        assert not (home/'resumed').exists() and not (home/'finished').exists()
        assert all(path.read_bytes()==data for path,data in saved.items())
        assert invoke(supervisor + ['--available']).returncode == 0
        (home/'finish').touch()
        assert invoke(close).returncode == 0
        assert (home/'finished').read_text().splitlines() == ['task']
    finally:
        if runner.poll() is None:
            runner.terminate()
            runner.wait(timeout=15)
    print('ok - the owner retired a stopped teardown, kept the exclusive guard and allowed one later close')

    # This process stands in for the archiver. Its parent owns the
    # allocation, so repeated refusals share the original wait budget.
    alloc = state/'.task-set.lock'
    alloc.mkdir()
    (alloc/'role').write_text('task-spawn\n')
    (alloc/'pid').write_text(f'{os.getppid()}\n')
    os.utime(alloc/'pid', (1,1))
    archive = supervisor + ['--archive', pid, pid, '0', '10', '1', 'task', '--preserve', '--legacy-record',
                            '--preserve-if', 'parked', 'g1', str(home)]
    assert invoke(archive).returncode == 76
    assert (home/'finished').read_text().splitlines() == ['task']
    (alloc/'pid').write_text(pid+'\n')
    os.utime(alloc/'pid', (1,1))
    assert invoke(archive).returncode == 0, 'another allocator interfered with an independent close'
    print('ok - a reclaim yields before starting another close on an expired task-set allocation')

    check = runpy.run_path(str(bin_dir/'fm-cleanup-pressure.py'))
    recover = check['stopped_close']
    row = check['Process']
    uid = os.geteuid()
    alarm, progress = state/'.watch-worker-completion.stalled', state/'.watch-worker-completion.progress'
    (owner/'pid').write_text('111\n')
    alarm.write_text('111\n')
    (watch/'pid').write_text('222\n')
    old = time.time() - 800
    os.utime(owner/'pid', (old,old))
    def identity(p):
        return table[p].parent, uid, 'birth-'+str(p)
    table = {111:row(111,1,uid,'S',810,7,'start','bash'), 222:row(222,8,uid,'S',200,7,'other','bash'),
             333:row(333,111,uid,'S',805,7,'start-1','bash'),444:row(444,333,uid,'T',803,540,'start-2','bash')}
    calls = []
    def no_real_signal(p,sig):
        calls.append((p,sig))
    def fresh():
        return table.copy()
    with patch.dict(recover.__globals__, inventory=fresh, descriptors=lambda *a: {444}, SAMPLE_SECONDS=0), \
         patch.object(process,'process_info',side_effect=identity), \
         patch.object(os,'pidfd_open',return_value=None,create=True), \
         patch.object(os,'kill',side_effect=no_real_signal), patch.dict(os.environ,FM_WORKER_CLOSE_TIMEOUT_SECS='300'):
        assert recover(home,script,fresh(),False)[0]['outcome']=='observed'
        for k,delta in [(111,dict(parent=12)),(111,dict(age=12)),(333,dict(uid=uid+1)),
                        (444,dict(state='R')),(444,dict(state='t')),(444,dict(age=10)),(444,dict(command='git'))]:
            with patch.dict(table,{k:table[k]._replace(**delta)}):
                assert not recover(home,script,fresh(),True)
        with patch.dict(table,{445:table[444]._replace(pid=445,parent=444)}):
            assert not recover(home,script,fresh(),True)
        with patch.dict(recover.__globals__,descriptors=lambda *a:set()):
            assert not recover(home,script,fresh(),True)
        alarm.write_text('222\n')
        assert not recover(home,script,fresh(),True)
        alarm.write_text('111\n')
        progress.write_text('111\n')
        assert not recover(home,script,fresh(),True)
        progress.unlink()
        with (state/'.watch-worker-close.guard').open('r+') as guard:
            fcntl.flock(guard, fcntl.LOCK_EX | fcntl.LOCK_NB)
            assert not recover(home,script,fresh(),True)
        births = [identity(p) for p in (111,333,444)]
        with patch.object(process,'process_info',side_effect=births*4+[(333,uid,'new-birth')]):
            assert not recover(home,script,fresh(),True)
        with patch.dict(recover.__globals__, inventory=lambda:table | {444:table[444]._replace(state='R')}):
            assert not recover(home,script,fresh(),True)
        assert calls == []
        result = recover(home,script,fresh(),True)
        assert calls == [(444,signal.SIGKILL)] and result[0]['pid']==444
        assert (owner/'pid').read_text()=='111\n' and alarm.read_text()=='111\n'
        assert all(path.read_bytes()==data for path,data in saved.items())
    print('ok - the legacy recovery simulation required a matching lock, alarm, script, birth and stopped orphan chain')
PY
