#!/usr/bin/env bash
# Exercise the real owned process tree and an active child before parking.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-worker-park-safe)
python3 -B - "$ROOT" "$TMP_ROOT" <<'PY'
from pathlib import Path
import json, os, runpy, sys
from types import SimpleNamespace
from unittest.mock import patch
root, scratch = map(Path, sys.argv[1:])
sys.path.insert(0, str(root/'bin'))
import fm_codex_process

state = scratch/'desktop'; state.mkdir()
scope = f'{state}/probe:launch'
meta = state/'probe.meta'
meta.write_text(f'process_scope={scope}\nspawn_gen=launch\nharness=codex\nbusy_gen=turn\nworktree={scratch}\n')
probe = runpy.run_path(str(root/'bin/fm-worker-processes.py'))['park_safe']
g = probe.__globals__
rows = {10:(1,'w'),11:(10,'s'),12:(11,'a'),13:(12,'one'),14:(12,'two')}
next_rows = rows.copy()
g['snapshot'] = lambda: snapshots.pop(0)
g['owned'] = lambda scope, rows, strict: dict(rows)
g['executable_and_args'] = lambda pid: procs[pid]
receipt = state/'probe.codex-owner.turn.json'
owner = dict(pid=12,workspace=str(scratch),identity=['start'],gen='turn',executable='/test/codex')
receipt.write_text(json.dumps(owner))
expected = '/usr/lib/chatgpt/resources/cua_node/bin/node_repl'
image = os.fsencode(expected)
procs = {10:('python3',[b'/bin/fm-worker-processes.py',b'run',os.fsencode(scope)]),
         11:('sh',[]),12:('codex',[]),13:('node_repl',[image,b'']),
         14:('node_repl',[image,b'--require-browser-access',b''])}
def check():
    global snapshots
    snapshots = [rows, next_rows]
    return probe(meta)
stat = Path.stat
resolve = Path.resolve
def tool_stat(path, *args, **kwargs):
    if str(path) == expected:
        return SimpleNamespace(st_uid=0,st_mode=0o100755)
    return stat(path,*args,**kwargs)
def tool_path(path, *args, **kwargs):
    return path if str(path) == expected else resolve(path,*args,**kwargs)
def native(pid):
    return SimpleNamespace(samefile=lambda other: str(other) == ('/test/codex' if pid == 12 else expected))
with patch.object(sys,'platform','linux'), patch.object(Path,'stat',tool_stat), \
     patch.object(Path,'resolve',tool_path), patch.object(fm_codex_process,'native_image',native), \
     patch.object(fm_codex_process,'worker_identity',return_value=['start']):
    assert check()==0, 'the two idle desktop tool hosts prevented retirement'
    rows[15]=(13,'work'); procs[15]=('command',[])
    assert check()==1, 'a tool with a live command was accepted'
    del rows[15]; next_rows[15]=(14,'new')
    assert check()!=0, 'new work started during the check'
    del next_rows[15]
    procs[13]=('node_repl',[image,b'script.js',b''])
    assert check()!=0, 'a user command is not an idle tool host'
    procs[13]=('node_repl',[b'/tmp/node_repl',b''])
    assert check()!=0, 'a matching basename alone was trusted'
    procs[13]=('node_repl',[image,b''])
    receipt.write_text(json.dumps(dict(owner,identity=['other'])))
    assert check()!=0, 'a receipt for another process birth was trusted'
    receipt.unlink()
    assert check()!=0, 'a tool host without a worker binding was trusted'
PY
pass 'only bundled Codex tool hosts with a verified idle process tree can park'
python3 - "$ROOT" "$TMP_ROOT" <<'PY'
import os, pathlib, signal, subprocess, sys, time
root, tmp = map(pathlib.Path, sys.argv[1:])
tool = root / 'bin/fm-worker-processes.py'
state = tmp / 'state'; state.mkdir()
scope = f'{state}/worker:fixture'
meta = state / 'worker.meta'
meta.write_text(f'process_scope={scope}\nspawn_gen=fixture\nharness=codex\n')
if sys.platform == 'darwin':
    # Use a real Mach-O executable with the harness name so KERN_PROCARGS2
    # observes the same executable/argument boundaries as a native launch.
    import shutil, shlex
    harness = tmp / 'codex'
    shutil.copy2('/bin/sleep', harness)
    env = dict(os.environ, FM_WORKER_PROCESS_SCOPE=scope)
    worker = subprocess.Popen([sys.executable, str(tool), 'run', scope,
                               f'{shlex.quote(str(harness))} 120; :'], env=env)
    def check(verb):
        return subprocess.run([sys.executable, str(tool), verb, str(meta)]).returncode
    try:
        for _ in range(100):
            if check('park-safe') == 0:
                break
            time.sleep(.1)
        else:
            raise AssertionError('native idle worker could not be verified')
        child = subprocess.Popen(['/bin/sleep', '120'], env=env)
        try:
            assert check('park-safe') == 1, 'a scoped child must prevent parking'
        finally:
            child.terminate()
            child.wait(timeout=10)
        assert check('park-safe') == 0
    finally:
        worker.terminate()
        worker.wait(timeout=20)
    assert check('park-gone') == 0
    sys.exit(0)
if sys.platform != 'linux':
    assert subprocess.run([sys.executable, str(tool), 'park-safe', str(meta)]).returncode == 2
    sys.exit(0)
agent = tmp / 'agent.py'
mode = tmp / 'mode.py'
mode.write_text('''import ctypes, pathlib, subprocess, sys, time\nctypes.CDLL(None).prctl(15, b"codex-code-mode", 0, 0, 0)\np=pathlib.Path(sys.argv[1]); (p/"ready").touch()\nwhile not (p/"start").exists(): time.sleep(.05)\nc=subprocess.Popen(["sleep", "60"]); (p/"started").touch()\nwhile not (p/"stop").exists(): time.sleep(.05)\nc.terminate(); c.wait(); (p/"stopped").touch()\nwhile not (p/"detach").exists(): time.sleep(.05)\nsubprocess.run(["sh", "-c", "sleep 60 & echo $! > " + str(p/"leftover.pid")]); (p/"detached").touch()\nwhile not (p/"churn").exists() and not (p/"exit").exists(): time.sleep(.05)\nif (p/"churn").exists(): subprocess.run(["sh", "-c", "(while :; do sleep .01; done) >/dev/null 2>&1 & echo $! > " + str(p/"churn.pid")]); (p/"churning").touch()\nwhile not (p/"exit").exists(): time.sleep(.05)\n''')
agent.write_text('''import ctypes, pathlib, subprocess, sys\nctypes.CDLL(None).prctl(15, b"codex", 0, 0, 0)\np=pathlib.Path(sys.argv[1]); c=subprocess.Popen([sys.executable, str(p/"mode.py"), str(p)]); c.wait()\n''')
import shlex
command = f'{shlex.quote(sys.executable)} {shlex.quote(str(agent))} {shlex.quote(str(tmp))}; :'
worker = subprocess.Popen([sys.executable, str(tool), 'run', scope, command],
                          env=dict(os.environ, FM_WORKER_PROCESS_SCOPE=scope))
def wait(name):
    for _ in range(600):
        if (tmp / name).exists(): return
        if worker.poll() is not None: raise AssertionError('worker exited before ' + name)
        time.sleep(.1)
    raise AssertionError('worker did not reach ' + name)
def probe(verb='park-safe'):
    return subprocess.run([sys.executable, str(tool), verb, str(meta)]).returncode
try:
    wait('ready')
    assert probe() == 0, 'idle worker was not recognized'
    meta.write_text(f'process_scope={scope}\nspawn_gen=fixture\nbusy_gen=fixture\nharness=codex-cli\n')
    assert probe() == 0, 'recorded harness aliases did not use the control adapter'
    assert probe('park-gone') == 1, 'live worker was incorrectly treated as gone'
    (tmp/'start').touch(); wait('started')
    assert probe() == 1, 'live child was incorrectly treated as safe'
    (tmp/'stop').touch(); wait('stopped')
    assert probe() == 0, 'worker did not become safe after its child exited'
    # A process orphaned by a command that ended is a leftover, not work.
    (tmp/'detach').touch(); wait('detached')
    leftover = int((tmp/'leftover.pid').read_text())
    assert probe() == 0, 'a leftover orphaned by an ended command blocked parking'
    outsider = subprocess.Popen(['sleep', '60'], env=dict(os.environ, FM_WORKER_PROCESS_SCOPE=scope))
    try:
        assert probe() == 1, 'a scoped process under another live parent was treated as a leftover'
    finally:
        outsider.terminate(); outsider.wait(timeout=10)
    os.kill(leftover, signal.SIGTERM)
    # A leftover that keeps starting short commands is still a leftover: its
    # children that exit during the check cannot make the scope unverifiable.
    (tmp/'churn').touch(); wait('churning')
    churn = int((tmp/'churn.pid').read_text())
    try:
        for _ in range(3):
            assert probe() == 0, 'short-lived children of a leftover made the scope unverifiable'
    finally:
        os.kill(churn, signal.SIGTERM)
    meta.write_text('spawn_gen=fixture\nharness=codex\n')
    assert probe() == 2, 'missing scope was not unknown'
finally:
    (tmp/'exit').touch()
    try: worker.wait(timeout=20)
    except subprocess.TimeoutExpired:
        worker.send_signal(signal.SIGTERM); worker.wait(timeout=20)
meta.write_text(f'process_scope={scope}\nspawn_gen=fixture\nbusy_gen=fixture\nharness=codex\n')
assert probe('park-gone') == 0, 'empty scope did not permit interrupted park recovery'
PY
pass 'parking waits for owned children, accepts leftovers even while they churn, and refuses an unknown scope'
