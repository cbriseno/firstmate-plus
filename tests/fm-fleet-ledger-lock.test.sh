#!/usr/bin/env bash
# Locked card/backlog publications retain their resulting values without
# sampling the fleet; status and dispatch events retain their observations.
set -euo pipefail
# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
command -v tasks-axi >/dev/null || { printf 'SKIP: tasks-axi required\n'; exit 0; }
export FM_LIVE=0
python3 - "$ROOT" <<'PY'
import fcntl, json, os, pathlib, shutil, subprocess, sys, tempfile, time

root = pathlib.Path(sys.argv[1])
with tempfile.TemporaryDirectory(prefix='fm-fleet-ledger-lock-') as tmp:
    home = pathlib.Path(tmp)
    for name in ('data', 'state', 'config', 'code/bin'):
        (home / name).mkdir(parents=True)
    (home / 'config/fleet-ledger').touch()
    (home / 'data/.work.lock').touch()
    (home / 'data/backlog.md').write_text('## Queued\n\n- [ ] proof - Proof (repo: alpha)\n')
    # Isolate only the costly observation seam. Everything from the public
    # mutation wrapper to canonical parsing, locks and ledger append is real.
    code = home / 'code/bin'
    for source in (root / 'bin').iterdir():
        target = code / source.name
        if source.name in ('fm-tasks-axi.sh', 'fm_delivery.py', 'fm_work_lock.py', 'fm_work_ledger.py',
                           'fm-fleet-ledger.sh'):
            shutil.copy2(source, target)
        elif source.name != 'fm-fleet-snapshot.sh':
            target.symlink_to(source)
    sampled = home / 'sampled'
    (code / 'fm-fleet-snapshot.sh').write_text(
        '#!/usr/bin/env bash\nprintf sampled >> "$FM_HOME/sampled"\n'
        'printf \'{"main_inventory":null,"tasks":[]}\\n\'\n')
    env = {k:v for k,v in os.environ.items() if not k.startswith(('FM_', 'TASKS_AXI_'))}
    env.update(FM_HOME=str(home), FM_LIVE='0')
    wrapper = ['bash', str(code / 'fm-tasks-axi.sh')]
    queue = home / 'data/.work-ledger'
    def execute(argv):
        result = subprocess.run(argv, env=env, text=True, capture_output=True, timeout=20)
        assert result.returncode == 0, (argv, result.stdout, result.stderr)
        return result.stdout
    def records():
        return [json.loads(line) for line in (home / 'state/fleet-ledger.jsonl').read_text().splitlines()]
    def wait_drained():
        for _ in range(600):
            if not any(e.name.isdigit() for e in queue.iterdir()):
                with (queue / '.drainer.lock').open('a') as lock:
                    try:
                        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    except BlockingIOError:
                        pass
                    else:
                        return
            time.sleep(0.1)
        raise AssertionError('work ledger queue never drained')
    progress = {'steps': [{'label': 'Fix', 'state': 'done'}, {'label': 'Checks', 'state': 'active'}]}
    draft = home / 'input.json'
    draft.write_text(json.dumps({'phase': 'implementation', 'progress': progress}))
    value = json.loads(execute(wrapper + ['presentation', 'proof', '--presentation-file', str(draft)]))
    assert value['ok'] and value['state'] == 'published' and value['evidence']['available']
    assert value['lifecycle']['evidence']['current'] and value['presentation']['progress'] == progress
    execute(wrapper + ['update', 'proof', '--priority', '1'])
    wait_drained()
    entities = records()
    assert entities[-2]['event'] == 'task.presentation'
    assert entities[-2]['value']['presentation']['progress'] == progress
    assert entities[-1]['event'] == 'task.changed' and entities[-1]['value']['task']['priority'] == 1
    assert not sampled.exists(), 'card and backlog events must not sample the fleet under the work lock'
    status = home / 'state/proof.status'
    status.write_text('working [at=1793511394]: observation\n')
    ledger = ['bash', str(code / 'fm-fleet-ledger.sh')]
    execute(ledger + ['appended', str(home / 'config'), str(status)])
    assert sampled.read_text() == 'sampled', 'status publication still samples the fleet'
    assert records()[-1]['event'] == 'task.status' and records()[-1]['observation']['tasks'] == []
    execute(ledger + ['dispatched', 'proof', 'ship', 'alpha', 'codex', ''])
    # Within FM_FLEET_OBSERVATION_REUSE_SECS the dispatch reuses the status observation.
    assert sampled.read_text() == 'sampled', 'dispatch resampled instead of reusing a fresh observation'
    assert records()[-1]['event'] == 'task.dispatched' and records()[-1]['observation']['tasks'] == []
    print('PASS: card/backlog values publish without fleet sampling; status/dispatch observations remain')
    # Hold the real fleet lock with this live fixture PID. The first
    # presentation commits and returns while the fleet append is impossible.
    fleet_lock = home / 'state/.fleet-ledger.lock'
    fleet_lock.mkdir()
    (fleet_lock / 'pid').write_text(str(os.getpid()) + '\n')
    try:
        before = len(records())
        result = json.loads(execute(wrapper + ['presentation', 'proof', '--summary', 'Queued update']))
        assert result['presentation']['summary'] == 'Queued update'
        assert len(records()) == before, 'presentation bypassed the fleet ledger lock'
        assert list(queue.glob('.committed-*')), 'queued presentation lost its journal'
    finally:
        (fleet_lock / 'pid').unlink()
        fleet_lock.rmdir()
    wait_drained()
    assert records()[-1]['value']['presentation']['summary'] == 'Queued update'
    print('PASS: presentation returns with the fleet ledger locked and publishes on release')
    # The legacy drain lock can still be held by a publisher running an old
    # version during an upgrade. The new drainer must take over on release.
    holder = os.open(queue / '.publish.lock', os.O_CREAT | os.O_WRONLY, 0o600)
    fcntl.flock(holder, fcntl.LOCK_EX)
    before = len(records())
    execute(wrapper + ['update', 'proof', '--priority', '2'])
    assert len(records()) == before, 'a mutation published while another drain held the queue'
    assert list(queue.glob('.committed-*')), 'the committed batch lost its mark'
    os.close(holder)
    wait_drained()
    changed = [r['value']['task']['priority'] for r in records()[before:] if r['event'] == 'task.changed']
    assert changed == [2], changed
    left = [e.name for e in queue.iterdir() if e.name.isdigit() or e.name.startswith('.committed-')]
    assert not left, left
    print('PASS: a live legacy drain leaves mutations free and the new drainer takes over')
    # Both old-style unmarked batches and new marked batches must drain in order.
    holder = os.open(queue / '.publish.lock', os.O_CREAT | os.O_WRONLY, 0o600)
    fcntl.flock(holder, fcntl.LOCK_EX)
    before = len(records())
    titles = ['Proof %d' % number for number in range(10)]
    for title in titles[:-1]:
        execute(wrapper + ['update', 'proof', '--title', title])
    oldest = min(queue.glob('.committed-*'))
    oldest.unlink()
    os.close(holder)
    execute(wrapper + ['update', 'proof', '--title', titles[-1]])
    wait_drained()
    published = [r['value']['task']['title'] for r in records()[before:] if r['event'] == 'task.changed']
    assert published == titles, published
    left = [e.name for e in queue.iterdir() if e.name.isdigit() or e.name.startswith('.committed-')]
    assert not left, left
    print('PASS: a long backlog drains in order without the caller')
PY
