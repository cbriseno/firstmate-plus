#!/usr/bin/env bash
# Ownership, interrupted publication, and retry through the factory settings CLI.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-config-defaults)
python3 -I - "$ROOT" "$TMP_ROOT" <<'PY' || fail "factory defaults verification"
from pathlib import Path
import subprocess
import sys

root, scratch = map(Path, sys.argv[1:])
script = root / "bin/fm-config-defaults.py"
bundle = scratch / "defaults/config"
config = scratch / "local"
bundle.mkdir(parents=True)
config.mkdir()
data = bundle / "primary-effort"
local = config / data.name
command = [sys.executable, "-I", str(script), str(scratch), str(config)]


def apply(expected=0):
    result = subprocess.run(command, capture_output=True, text=True)
    assert result.returncode == expected, (result.returncode, result.stderr)
    return result.stderr


def interrupt(published):
    # Stop the real CLI at an operating-system publication boundary, with no
    # cleanup from the interrupted process. Audit hooks run before the syscall.
    marker = r"""
import os, runpy, sys
from pathlib import Path
script, checkout, config, target, published = sys.argv[1:]
observed = False

def stop(event, args):
    global observed
    if event == "os.link" and not int(published) and str(args[1]) == target:
        os._exit(91)
    if event == "os.rename":
        if str(args[1]) == target:
            observed = True
        elif observed and int(published) and Path(args[1]).name == "journal.json":
            os._exit(91)

sys.addaudithook(stop)
sys.argv = [script, checkout, config]
runpy.run_path(script, run_name="__main__")
"""
    result = subprocess.run(
        [sys.executable, "-I", "-c", marker, *command[2:], str(local), str(int(published))],
        capture_output=True, text=True,
    )
    assert result.returncode == 91, (result.returncode, result.stderr)


data.write_text("low\n")
interrupt(published=False)
assert not local.exists()
local.write_text("low\n")
data.write_text("medium\n")
assert "local value differs" in apply()
assert local.read_text() == "low\n", "retry claimed an independent file with the interrupted bytes"

local.unlink()
assert not apply()
assert local.read_text() == "medium\n"
data.write_text("high\n")
interrupt(published=True)
assert local.read_text() == "high\n"
data.write_text("xhigh\n")
assert not apply()
assert local.read_text() == "xhigh\n", "retry lost ownership of the published file"

local.write_text("operator override\n")
assert "config/primary-effort: local value differs" in apply()
assert local.read_text() == "operator override\n"
local.chmod(0)
assert "cannot read local file" in apply(expected=1)
assert local.stat().st_mode & 0o777 == 0
local.chmod(0o600)
assert local.read_text() == "operator override\n"

local.unlink()
external = scratch / "external"
external.write_text("outside configuration\n")
local.symlink_to(external)
assert "cannot read local file" in apply(expected=1)
assert local.is_symlink() and external.read_text() == "outside configuration\n"

local.unlink()
readers = [subprocess.Popen(command) for _ in range(4)]
assert [reader.wait(timeout=30) for reader in readers] == [0] * len(readers)
assert local.read_text() == "xhigh\n"
data.write_text("high\n")
assert not apply()
assert local.read_text() == "high\n"
PY
pass "interrupted and concurrent publication converges without claiming unrelated files"
