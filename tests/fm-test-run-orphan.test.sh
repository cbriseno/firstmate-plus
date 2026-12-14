#!/usr/bin/env bash
# An unregistered orphan is cancelled without touching another checkout.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
python3 - "$ROOT" <<'PY'
import os, pathlib, shutil, signal, subprocess, sys, tempfile, time
root = pathlib.Path(sys.argv[1])
with tempfile.TemporaryDirectory() as temp:
    base = pathlib.Path(temp)
    locks = base / 'locks'
    locks.mkdir()
    runners = []
    launchers = []
    def alive(pid):
        status = subprocess.run(['ps', '-o', 'stat=', '-p', str(pid)], capture_output=True, text=True).stdout.strip()
        return bool(status) and not status.startswith('Z')
    try:
        for name in ('a', 'b'):
            copy = base / name
            for directory in ('bin', 'tests', 'tmp'):
                (copy / directory).mkdir(parents=True, exist_ok=True)
            for filename in ('fm-test-run.sh', 'fm-timeout-lib.sh'):
                shutil.copy(root / 'bin' / filename, copy / 'bin')
            shutil.copy(root / 'tests/git-config-helpers.sh', copy / 'tests')
            shutil.copy(root / 'tests/fm-test-home.sh', copy / 'tests')
            test = copy / 'tests/probe.test.sh'
            test.write_text('#!/usr/bin/env bash\nprintf "%s\\n" "$$" > suite.pid\nexec sleep 120\n')
            test.chmod(0o755)
            # Only the outer suite takes host capacity. The two nested
            # cancellation fixtures have no governor installation.
            env = dict(os.environ, TMPDIR=str(copy / 'tmp'), FM_TEST_LOCK_DIR=str(locks),
                       FM_TEST_SKIP_HOST_LOCK='1', FM_USAGE_PROFILE='off', FM_LIVE='0')
            with (copy / 'log').open('w') as log:
                launcher = subprocess.Popen(
                    ['bash', '-c', '"$1" tests/probe.test.sh & echo $! > runner.pid; wait',
                     'launcher', str(copy / 'bin/fm-test-run.sh')],
                    cwd=copy, env=env, stdout=log, stderr=log)
            launchers.append(launcher)
            for _ in range(200):
                if (copy / 'runner.pid').exists() and (copy / 'runner.pid').stat().st_size: break
                if launcher.poll() is not None: raise AssertionError((copy / 'log').read_text())
                time.sleep(.1)
            else: raise AssertionError('runner did not register its PID')
            runners.append((int((copy / 'runner.pid').read_text()), copy, env))
            for _ in range(200):
                if (copy / 'suite.pid').exists(): break
                if launcher.poll() is not None: raise AssertionError((copy / 'log').read_text())
                time.sleep(.1)
            else: raise AssertionError('suite did not start')
            launcher.terminate()
            launcher.wait(timeout=10)
        pid, copy, env = runners[0]
        # The same checkout can also be validating a newer revision. Bind
        # a selective cancellation to the exact runner and scratch receipt.
        other = copy / 'tests/second.test.sh'
        other.write_text('#!/usr/bin/env bash\necho "$$" > second.pid\nexec sleep 120\n')
        other.chmod(0o755)
        with (copy / 'second.log').open('w') as log:
            sibling = subprocess.Popen([copy / 'bin/fm-test-run.sh', 'tests/second.test.sh'],
                                       cwd=copy, env=env, stdout=log, stderr=log)
        try:
            for _ in range(300):
                if (copy / 'second.pid').exists() and (copy / 'second.pid').stat().st_size: break
                if sibling.poll() is not None: raise AssertionError((copy / 'second.log').read_text())
                time.sleep(.1)
            else: raise AssertionError('sibling did not start')
            entry = locks / f'firstmate-testrun-{os.getuid()}-{sibling.pid}.activity'
            scratch, started = entry.read_text().splitlines()
            def cancel_one(checkout, expected):
                return subprocess.run([root / 'bin/fm-test-run.sh', '--cancel-run', checkout,
                                       str(sibling.pid), expected], env=env, text=True,
                                      capture_output=True, timeout=45)
            assert cancel_one(runners[1][1], scratch).returncode != 0
            assert cancel_one(copy, scratch + '.old').returncode != 0
            entry.write_text(scratch + '\nstale\n')
            assert cancel_one(copy, scratch).returncode != 0
            entry.write_text(scratch + '\n' + started + '\n')
            assert sibling.poll() is None and alive(pid) and alive(runners[1][0])
            result = cancel_one(copy, scratch)
            assert result.returncode == 0, result.stderr
            sibling.wait(timeout=15)
            assert not alive(int((copy / 'second.pid').read_text()))
            assert alive(pid) and alive(int((copy / 'suite.pid').read_text()))
            assert alive(runners[1][0])
            print('ok - exact cancellation checks the checkout, scratch and start time and preserves siblings')
        finally:
            if sibling.poll() is None:
                sibling.terminate()
                sibling.wait(timeout=20)
        (locks / f'firstmate-testrun-{os.getuid()}-{pid}.root').unlink()
        result = subprocess.run([str(root / 'bin/fm-test-run.sh'), '--cancel-copy', str(copy)], cwd=root, env=env, text=True, capture_output=True, timeout=45)
        assert result.returncode == 0, result.stderr
        for _ in range(100):
            if not alive(pid): break
            time.sleep(.1)
        assert not alive(pid), 'unregistered runner remains alive: ' + result.stdout
        assert not alive(int((copy / 'suite.pid').read_text())), 'orphan suite remains alive after cancellation'
        assert alive(runners[1][0]) and alive(int((runners[1][1] / 'suite.pid').read_text())), 'other copy was stopped'
        print('ok: unregistered run stopped; other copy remains active')
    finally:
        for launcher in launchers:
            if launcher.poll() is None:
                launcher.terminate()
                launcher.wait(timeout=10)
        for pid, copy, env in runners:
            if alive(pid): os.kill(pid, signal.SIGTERM)
        for pid, copy, env in runners:
            for _ in range(200):
                if not alive(pid): break
                time.sleep(.1)
            if alive(pid): os.kill(pid, signal.SIGKILL)
PY
