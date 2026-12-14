#!/usr/bin/env bash
# Behavior tests for bin/fm-bash32-gate.sh: the publication walkthrough's Bash 3.2 / macOS-tools step.
# A Bash 4+ feature on the critical path, and a GNU-only tool option, must fail the gate.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

GATE="$ROOT/bin/fm-bash32-gate.sh"
TMP_ROOT=$(fm_test_tmproot fm-bash32-gate)

fail() { echo "not ok - $1"; exit 1; }

# A task's own cache falls back to the shared one, and build reuses a Bash 3.2
# this machine already has instead of downloading and compiling another.
SHARED="$TMP_ROOT/xdg/firstmate/bash-3.2.57"
mkdir -p "$SHARED" "$TMP_ROOT/nonet"
printf '#!/bin/sh\necho "3.2.57(1)-release"\n' >"$SHARED/bash"
printf '#!/bin/sh\nexit 97\n' >"$TMP_ROOT/nonet/curl"
chmod +x "$SHARED/bash" "$TMP_ROOT/nonet/curl"
want="$SHARED/bash"
case "$(/bin/bash -c 'echo "$BASH_VERSION"' 2>/dev/null)" in 3.2.*) want=/bin/bash ;; esac
out=$(env -u FM_BASH32 PATH="$TMP_ROOT/nonet:$PATH" XDG_CACHE_HOME="$TMP_ROOT/xdg" \
  FM_BASH32_CACHE="$TMP_ROOT/task-cache" bash "$GATE" build 2>&1) || fail "build must reuse the shared Bash 3.2: $out"
[ "$out" = "$want" ] || fail "build must report the Bash 3.2 it reused, got: $out"
[ ! -e "$TMP_ROOT/task-cache/bash" ] || fail "build must not copy or compile another Bash 3.2"
out=$(env -u FM_BASH32 XDG_CACHE_HOME="$TMP_ROOT/xdg" FM_BASH32_CACHE="$TMP_ROOT/task-cache" bash "$GATE" bash-path) ||
  fail "a task cache without Bash 3.2 must fall back to the shared cache"
[ "$out" = "$want" ] || fail "bash-path must name the shared Bash 3.2, got: $out"
echo "ok - a task cache falls back to the shared Bash 3.2 and build reuses it"

python3 -B - "$ROOT" "$TMP_ROOT" <<'PY' || fail "Bash 3.2 job admission selection"
from pathlib import Path
import shutil, sys
root, tmp = map(Path, sys.argv[1:])
sys.path.insert(0, str(root / 'bin'))
from fm_governor import governs_itself
gate = str(root / 'bin/fm-bash32-gate.sh')
suite = 'tests/fm-governor.test.sh'
assert governs_itself(['env', 'FM_TEST_ONLY=case', 'bash', gate, 'run', suite])
assert governs_itself([gate, 'run'])
for args in (['build'], ['env', str(tmp)], ['run', '--root', str(tmp), suite]):
    assert not governs_itself(['bash', gate, *args]), args
assert not governs_itself(['bash', '-c', 'bash "$1" run', '_', gate])
assert not governs_itself(['env', 'FM_USAGE_PROFILE=off', 'bash', gate, 'run', suite])
# A newer gate paired with a pre-admission runner must keep the outer budget.
copy = tmp / 'legacy'
copy.mkdir()
shutil.copy(gate, copy)
(copy / 'fm-test-run.sh').write_text('#!/bin/bash\nexit 0\n')
assert not governs_itself(['bash', str(copy / 'fm-bash32-gate.sh'), 'run', suite])
PY
echo "ok - only the installed per-suite runner can own a direct Bash 3.2 test job"

bash "$GATE" bash-path >/dev/null 2>&1 || { echo "skip: no Bash 3.2 (FM_BASH32, macOS /bin/bash or the cached build)"; exit 0; }

# GNU-only tool use is refused, portable use passes through.
mkdir -p "$TMP_ROOT/first tools" "$TMP_ROOT/later"
for name in 'first tools' later; do
  printf '#!/bin/sh\necho "%s"\n' "$name" > "$TMP_ROOT/$name/choice"
  chmod +x "$TMP_ROOT/$name/choice"
done
ENVDIR=$(PATH="$TMP_ROOT/first tools:$TMP_ROOT/later:$PATH" bash "$GATE" env "$TMP_ROOT/env") || fail "env directory"
[ "$(PATH="$ENVDIR" choice)" = 'first tools' ] || fail "lost PATH order or split a tool directory at a space"
printf 'a\nb\n' >"$TMP_ROOT/f"
PATH="$ENVDIR:$PATH" sed -i 's/a/c/' "$TMP_ROOT/f" 2>/dev/null && fail "sed -i without a suffix argument must be refused"
PATH="$ENVDIR:$PATH" date -d yesterday >/dev/null 2>&1 && fail "date -d must be refused"
[ "$(PATH="$ENVDIR" date -u -r 1700000000 +%Y%m%d%H%M.%S)" = 202311142213.20 ] ||
  fail "BSD date -r must accept epoch seconds"
PATH="$ENVDIR:$PATH" grep -P a "$TMP_ROOT/f" >/dev/null 2>&1 && fail "grep -P must be refused"
PATH="$ENVDIR:$PATH" head -n -1 "$TMP_ROOT/f" >/dev/null 2>&1 && fail "head -n -1 must be refused"
[ "$(PATH="$ENVDIR:$PATH" head -1 "$TMP_ROOT/f")" = a ] || fail "head -1 must pass"
PATH="$ENVDIR:$PATH" sed -i '' 's/a/c/' "$TMP_ROOT/f" 2>/dev/null || PATH="$ENVDIR:$PATH" sed -e 's/a/c/' "$TMP_ROOT/f" >/dev/null || fail "portable sed must pass"
PATH="$ENVDIR:$PATH" command -v timeout >/dev/null 2>&1 && [ "$(PATH="$ENVDIR" command -v timeout)" ] && fail "timeout must be hidden"
[ "$(PATH="$ENVDIR" stat -f '%z' "$TMP_ROOT/f")" = 4 ] || fail "BSD stat must report the file size"
echo "ok - GNU-only tool options are refused and portable ones pass"

# The real gate must leave one local admission with the task that owns it.
python3 -B - "$ROOT" "$TMP_ROOT" "$(bash "$GATE" bash-path)" <<'PY' || fail "Bash 3.2 test admission"
import json, os, shutil, subprocess, sys
from pathlib import Path
root, tmp, interpreter = map(Path, sys.argv[1:])
repo = tmp / 'scheduled'
for directory in ('bin', 'tests', 'locks', 'config'):
    (repo / directory).mkdir(parents=True)
for name in ('fm-bash32-gate.sh', 'fm-test-run.sh', 'fm-governor.py', 'fm_governor.py',
             'fm_owned_wait.py', 'fm_test_slots.py', 'fm-timeout-lib.sh'):
    shutil.copy(root / 'bin' / name, repo / 'bin' / name)
for name in ('git-config-helpers.sh', 'fm-test-home.sh'):
    shutil.copy(root / 'tests' / name, repo / 'tests' / name)
fixture = repo / 'machine.json'
fixture.write_text(json.dumps(dict(hardware=dict(cores=4, memory=8 * 2**30, swap=0),
    sample=dict(outside=0, runnable=0.5, available=4 * 2**30, swapin=0,
                psi_some=None, psi_full=None, pressure_level=1))))
proof = repo / 'grants'
(repo / 'tests/local.test.sh').write_text("""#!/bin/bash
python3 -B - <<'READ'
from pathlib import Path
import json, os
records = [json.loads(f.read_text()) for f in (Path(os.environ['FM_GOVERNOR_DIR']) / 'units').glob('*.json')]
Path(os.environ['PROOF']).write_text(json.dumps([[r['kind'], r['owner']] for r in records]))
READ
echo "ok - local fixture"
""")
env = dict(os.environ, FM_USAGE_PROFILE='occasional', FM_GOVERNOR_DIR=str(repo / 'pool'),
           FM_GOVERNOR_FIXTURE=str(fixture), FM_GOVERNOR_TIME_SCALE='0.1',
           FM_CONFIG_OVERRIDE=str(repo / 'config'), FM_TEST_LOCK_DIR=str(repo / 'locks'),
           FM_BASH32=str(interpreter), PROOF=str(proof), FM_LIVE='0')
for key in ('FM_GOVERNOR_UNIT', 'FM_LOAD_ROOT_TASK', 'FM_TEST_HOST_LOCKED', 'FM_TEST_SLOT_TOKEN',
            'FM_TEST_SKIP_HOST_LOCK', 'FM_TEST_ONLY', 'FM_TASK_ID', 'FM_TEST_LAUNCHER'):
    env.pop(key, None)
cmd = [sys.executable, '-B', 'bin/fm-governor.py', 'run', 'job', '--owner', 'owner', '--',
       'env', 'FM_LIVE=0', 'bash', 'bin/fm-bash32-gate.sh', 'run', 'tests/local.test.sh']
result = subprocess.run(cmd, cwd=repo, env=env, text=True, capture_output=True, timeout=90)
assert result.returncode == 0 and 'ok - local fixture' in result.stdout, (result.stdout, result.stderr)
grants = json.loads(proof.read_text())
assert grants == [['test', 'owner']], grants
PY
echo "ok - the Bash 3.2 runner receives one local test grant with the original owner"

# The injected regression of 2026-11-23: declare -A on the critical path fails the gate.
FAKE="$TMP_ROOT/root"; mkdir -p "$FAKE/bin" "$FAKE/tests"
cat >"$FAKE/bin/fm-test-run.sh" <<'RUNNER'
#!/usr/bin/env bash
for t in "$@"; do bash "$t" || exit 1; done
RUNNER
printf '#!/usr/bin/env bash\ndeclare -A seen\nseen[a]=1\n' >"$FAKE/tests/x.test.sh"
out=$(bash "$GATE" run --root "$FAKE" tests/x.test.sh 2>&1) && fail "declare -A must fail the gate: $out"
case "$out" in *"invalid option"*) ;; *) fail "expected the Bash 3.2 error, got: $out" ;; esac
cat >"$FAKE/tests/x.test.sh" <<'CASE'
#!/usr/bin/env bash
case "$BASH_VERSION" in 3.2.*) ;; *) exit 1 ;; esac
[ "${FM_TEST_REMOTE:-1}" = 0 ] || exit 1
seen=(1)
CASE
FM_TEST_REMOTE=1 bash "$GATE" run --root "$FAKE" tests/x.test.sh >/dev/null 2>&1 ||
  fail "the portability test must run under the local Bash 3.2 even with remote tests enabled"
echo "ok - declare -A on the critical path fails the gate and the portable form passes"
