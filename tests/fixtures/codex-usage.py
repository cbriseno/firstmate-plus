"""Run a lifecycle command against one synthetic, task-owned Codex endpoint."""
import json
import os
from pathlib import Path
import runpy
import socket
import subprocess
import sys
import tempfile
import threading

root = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(root / 'bin'))
activity = runpy.run_path(str(root / 'bin/fm-codex-activity.py'))
home = Path(os.environ['FM_HOME'])
state = Path(os.environ.get('FM_STATE_OVERRIDE') or home / 'state')
task, mode, *command = sys.argv[1:]
folder = Path(os.environ.get('FM_DATA_OVERRIDE') or home / 'data') / task
folder.mkdir(parents=True, exist_ok=True)
gen = 'test-generation'
sid = '11111111-1111-4111-8111-111111111111'
rollout = folder / 'sessions' / ('rollout-test-' + sid + '.jsonl')
rollout.parent.mkdir()
meta = state / (task + '.meta')
fields = dict(line.split('=', 1) for line in meta.read_text().splitlines() if '=' in line)
fields.update(harness='codex', busy_gen=gen, sessions_file=str(folder / 'sessions.jsonl'))
fields.setdefault('spawn_gen', 'test-launch')
meta.write_text(''.join(k + '=' + v + '\n' for k, v in fields.items()))
(state / (task + '.busy-gen')).write_text(gen + '\n')
header = dict(id=sid, source='vscode', cli_version='0.177.0', cwd=str(Path(fields['worktree']).resolve()))
(home / 'usage-workspace').write_text(header['cwd'])
status = home / 'inspect-state'
status.write_text('idle')
usage = dict(response_id='test-response', usage=dict(input_tokens=15, output_tokens=5))
rollout.write_text(''.join(json.dumps(row) + '\n' for row in [
    dict(type='session_meta', payload=header),
    dict(type='turn_context', payload=dict(model='unpriced-test-model')),
    dict(type='token_usage_record', payload=usage)]))
sessions = folder / 'sessions.jsonl'
sessions.write_text(json.dumps(dict(harness='codex', status='active', launch=fields['spawn_gen'],
                                    session=str(rollout))) + '\n')
peer = Path(__file__).with_name('codex-native-proxy.py')
reads = home / 'usage-reads'
def serve(server):
    while True:
        try:
            conn, _ = server.accept()
        except OSError:
            return
        with conn:
            if conn.recv(1, socket.MSG_PEEK):
                subprocess.run([sys.executable, str(peer)], stdin=conn, stdout=conn, check=True)

with tempfile.TemporaryDirectory(prefix='usage-', dir='/tmp') as tmp, socket.socket(socket.AF_UNIX) as server:
    endpoint = Path(tmp).resolve() / 'socket'
    server.bind(str(endpoint))
    server.listen()
    threading.Thread(target=serve, args=(server,), daemon=True).start()
    owner = dict(schema=1, gen=gen, pid=os.getpid(), identity=activity['identity'](os.getpid()),
                 executable=str(activity['native_image'](os.getpid()).resolve()), workspace=header['cwd'], source='vscode',
                 codex_home=str(folder.resolve()), version=header['cli_version'], endpoint=str(endpoint),
                 endpoint_identity=[endpoint.stat().st_dev, endpoint.stat().st_ino])
    (state / (task + '.codex-owner.' + gen + '.json')).write_text(json.dumps(owner))
    response = home / 'usage-response'
    sample = dict(threadId=sid, estimatedUsageCreditsMicros=1234500, groups=[],
                  estimatedUsageUsdMicros=99990000, nativeUsageUsdMicros=123456)
    if mode == 'probe':
        command = [sys.executable, str(root / 'bin/fm-codex-activity.py'), 'closing-usage', str(state), task]
        before = sessions.read_bytes()
        for bad in [None, dict(sample, threadId='wrong'), dict(balance=9999, threadId=sid),
                    *[dict(sample, estimatedUsageCreditsMicros=v) for v in (-1, False, 1.5, '3', None)]]:
            response.write_text(json.dumps(bad))
            subprocess.run(command, check=True)
            assert sessions.read_bytes() == before, bad
        assert len(reads.read_text().splitlines()) == 8
        (state / (task + '.busy-gen')).write_text('another-launch\n')
        response.write_text(json.dumps(sample))
        subprocess.run(command, check=True)
        assert len(reads.read_text().splitlines()) == 8 and sessions.read_bytes() == before
        (state / (task + '.busy-gen')).write_text(gen + '\n')
        for state_name in ('active', 'foreign', 'notLoaded'):
            status.write_text(state_name)
            subprocess.run(command, check=True)
            assert len(reads.read_text().splitlines()) == 8 and sessions.read_bytes() == before
        status.write_text('idle')
        reads.unlink()
        sample['estimatedUsageCreditsMicros'] = 0
    if mode == 'unavailable':
        (home / 'drop-usage').touch()
    response.write_text(json.dumps(sample))
    subprocess.run(command, check=True)
    assert reads.read_text().splitlines() == [sid], 'expected one thread-scoped closing read'
    row = json.loads(sessions.read_text())
    if mode == 'unavailable':
        assert not row.get('closing_credits'), row
    else:
        observation = row['closing_credits']
        assert observation['thread_id'] == sid and observation['micros'] == sample['estimatedUsageCreditsMicros']
        assert observation['observed_at'] and 'PRIVATE' not in sessions.read_text()
        assert 'nativeUsageUsdMicros' not in sessions.read_text()
    if mode == 'probe':
        subprocess.run([sys.executable, str(root / 'bin/fm_task_usage.py'), 'refresh', str(folder)], check=True)
        cache = json.loads((folder / 'usage.json').read_text())
        assert cache['credits']['observed'] == 0 and cache['credits']['complete']
        assert cache['credits']['observed_sessions'] == cache['credits']['total_sessions'] == 1
        assert cache['sessions'][0]['closing_credits'] == observation
        assert cache['unpriced_models'] == ['unpriced-test-model'] and not cache['usd_complete']
        assert cache['tokens_complete'] and cache['by'][0]['tokens'] == 20
        assert cache['by'][0]['usd'] == 0 and not cache['by'][0]['usd_known']
    print('ok - verified thread-only closing credits (' + mode + ')')
