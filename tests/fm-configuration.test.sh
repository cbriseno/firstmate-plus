#!/usr/bin/env bash
# Exercise configuration inspection, a confirmed local edit, and startup language.
set -euo pipefail

# shellcheck source=tests/lib.sh
. "${BASH_SOURCE[0]%/*}/lib.sh"

scratch=$(fm_test_tmproot fm-configuration)
FM_TEST_CLEANUP_DIRS+=("$scratch")
trap fm_test_cleanup EXIT
export FM_ROOT_OVERRIDE="$scratch/checkout" FM_HOME="$scratch/home"
export FM_CONFIG_OVERRIDE="$FM_HOME/config" FM_STATE_OVERRIDE="$FM_HOME/state"
factory="$FM_ROOT_OVERRIDE/defaults/config"
mkdir -p "$factory" "$FM_CONFIG_OVERRIDE" "$FM_STATE_OVERRIDE"
printf 'codex\n' > "$factory/crew-harness"
printf 'max-load1-per-core 8\n' > "$factory/lane-capacity-policy"
: > "$factory/status-archive"
printf 'fm-*\n' > "$factory/cleanup-temp-patterns"
printf '4\n' > "$FM_CONFIG_OVERRIDE/lane-capacity"
: > "$FM_CONFIG_OVERRIDE/cleanup-temp-patterns"

unset FM_LANGUAGE LC_ALL LC_MESSAGES
configured="$ROOT/bin/fm-configuration.py"
python3 -B - "$configured" <<'PY'
from contextlib import redirect_stdout
from io import StringIO
import json
import os
from pathlib import Path
import subprocess
import runpy
import sys
from unittest.mock import patch

tool = sys.argv[1]
os.environ['LANG'] = 'es_CA.UTF-8'
config = Path(os.environ['FM_CONFIG_OVERRIDE'])
checkout = Path(os.environ['FM_ROOT_OVERRIDE'])
factory = checkout / 'defaults/config'
def run(*args, text=None, **env):
    return subprocess.run([sys.executable, '-B', tool, *args], input=text,
                          capture_output=True, text=True, env={**os.environ, **env})

def inspect():
    result = run('show')
    assert result.returncode == 0, result.stderr
    return {row['name']: row for row in json.loads(result.stdout)}

rows = inspect()
assert rows['crew-harness']['origin'] == 'factory', rows
assert rows['crew-harness']['scope'] == 'shared', rows
assert rows['crew-harness']['value'] == 'codex\n', rows
assert rows['lane-capacity']['scope'] == 'machine', rows
assert rows['lane-capacity']['origin'] == 'local', rows
assert rows['lane-capacity']['value'] == '4\n', rows
assert rows['cleanup-temp-patterns']['value'] == '', rows
assert rows['cleanup-temp-patterns']['origin'] == 'local', rows
assert rows['language']['value'] == 'es-CA', rows
assert rows['language']['origin'] == 'system', rows
assert rows['status-archive']['enabled'] is True, rows

def apply_defaults():
    result = subprocess.run([sys.executable, '-I', str(Path(tool).with_name('fm-config-defaults.py')),
                             str(checkout), str(config)], capture_output=True, text=True)
    assert result.returncode == 0, result.stderr

apply_defaults()
managed = inspect()
assert managed['crew-harness']['origin'] == 'factory', managed
assert managed['lane-capacity-policy']['origin'] == 'factory', managed
assert managed['lane-capacity']['origin'] == 'local', managed
assert managed['cleanup-temp-patterns']['origin'] == 'local', managed

# An explicit preference equal to the current factory bytes is still local.
result = run('set', 'crew-harness', '--expect', managed['crew-harness']['local_version'], text='codex\n')
assert result.returncode == 0, result.stderr
result = run('set', 'status-archive', '--expect', managed['status-archive']['local_version'], text='off\n')
assert result.returncode == 0, result.stderr
(factory / 'crew-harness').write_text('claude\n')
apply_defaults()
assert inspect()['status-archive']['enabled'] is False
assert inspect()['crew-harness']['value'] == 'codex\n'
assert inspect()['crew-harness']['origin'] == 'local'
before_language = {p.name: p.read_bytes() for p in config.iterdir() if p.is_file()}

result = run('set', 'language', '--expect', rows['language']['local_version'], text='fr-CA\n')
assert result.returncode == 0, result.stderr
assert (config / 'language').read_text() == 'fr-CA\n'
assert (config / 'lane-capacity').read_text() == '4\n'
assert {p.name: p.read_bytes() for p in config.iterdir() if p.is_file() and p.name != 'language'} == before_language
assert inspect()['language']['value'] == 'fr-CA'
assert inspect()['language']['origin'] == 'local'
stale = run('set', 'language', '--expect', rows['language']['local_version'], text='en\n')
assert stale.returncode and 'changed' in stale.stderr, stale
assert (config / 'language').read_text() == 'fr-CA\n'
invalid = run('set', 'language', '--expect', inspect()['language']['local_version'], text='broken_language!')
assert invalid.returncode and 'language' in invalid.stderr, invalid

result = run('set', 'language', '--expect', inspect()['language']['local_version'], text='')
assert result.returncode == 0, result.stderr
assert (config / 'language').read_text() == ''
assert inspect()['language']['origin'] == 'system'
assert run('language', LANG='', LC_ALL='', LC_MESSAGES='').stdout == 'en\n'
assert run('language', LC_MESSAGES='ca_ES.UTF-8').stdout == 'ca-ES\n'
assert run('language', LC_ALL='invalid_locale!').stdout == 'en\n'
assert run('language', LC_ALL='C.UTF-8', FM_LANGUAGE='es-MX').stdout == 'es-MX\n'

for apple_locale, expected in [('fr_CA@calendar=gregorian', 'fr-CA'), ('invalid_locale!', 'en')]:
    output = StringIO()
    locale_env = dict(os.environ, LANG='', LC_ALL='', LC_MESSAGES='')
    with patch.dict(os.environ, locale_env, clear=True), patch.object(sys, 'platform', 'darwin'), \
            patch.object(sys, 'argv', [tool, 'language']), redirect_stdout(output), \
            patch.object(subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, apple_locale)) as defaults:
        try:
            runpy.run_path(tool, run_name='__main__')
        except SystemExit as done:
            assert done.code == 0
    assert output.getvalue() == expected + '\n'
    assert defaults.call_args.args[0] == ['/usr/bin/defaults', 'read', '-g', 'AppleLocale']

(config / 'crew-harness').unlink()
(config / 'crew-harness').symlink_to(config / 'missing')
result = run('show')
rows = {row['name']: row for row in json.loads(result.stdout)}
assert result.returncode and rows['crew-harness']['error'], result
assert rows['crew-harness']['value'] is None, rows
denied = run('set', 'crew-harness', '--expect', 'absent', text='claude\n')
assert denied.returncode and (config / 'crew-harness').is_symlink(), denied
PY
pass 'configuration distinguishes origin, scope, absence, empty values, and read errors'
pass 'confirmed edits preserve unrelated preferences and reject stale writes'
pass 'chat language honors POSIX locale precedence and a local preference'
