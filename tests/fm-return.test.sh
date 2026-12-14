#!/usr/bin/env bash
# Verify independent reviewed contributions in fm_return.py without touching a user's index.
set -eu
# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
export FM_LIVE=0
export TEST_BIN="$ROOT/bin"
tmp=$(fm_test_tmproot fm-return)
cd "$tmp"
python3 -B - <<'PY'
from pathlib import Path
import os
import subprocess
import sys
from types import SimpleNamespace

sys.path.insert(0, os.environ["TEST_BIN"])
from fm_return import combine, validate

def git(*args, env=None):
    return os.fsdecode(subprocess.check_output(["git", "-c", "core.hooksPath=/dev/null", *args],
                                               env={**os.environ, **(env or {})})).rstrip("\n")

def commit(message):
    git("add", "-A")
    git("-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", message)
    return git("rev-parse", "HEAD")

def rejected(action):
    try:
        action()
    except (RuntimeError, ValueError):
        return
    raise AssertionError("accepted an ambiguous grant")

git("init", "-q")
Path("old").write_text("remove")
Path("mode").write_text("run")
base = commit("Base")
Path("old").unlink()
Path("src").mkdir()
Path("src/one").write_text("one")
one = SimpleNamespace(head=commit("First"), paths=("old", "src/one"))
git("checkout", "-q", "--detach", base)
Path("src").mkdir(exist_ok=True)
Path("src/with space").write_bytes(b"two\0")
two = SimpleNamespace(head=commit("Second"), paths=("src/with space",))
git("checkout", "-q", "--detach", base)
Path("mode").chmod(0o755)
git("update-index", "--chmod=+x", "mode")
three = SimpleNamespace(head=commit("Third"), paths=("mode",))
Path("staged").write_text("unrelated")
git("add", "staged")
Path("staged").write_text("also unrelated")
original = git("write-tree")
parts = (one, two, three)
identity = ("Test Integration", "local@example.invalid")
result = combine(git, base, parts, *identity)
assert result == combine(git, base, parts, *identity)
assert git("rev-list", "--parents", "-1", result).split() == [result, one.head, two.head, three.head]
assert git("show", result + ":src/with space") == "two\0"
assert git("show", result + ":src/one") == "one"
assert git("ls-tree", result, "mode").startswith("100755 ")
assert not git("ls-tree", result, "old")
assert git("write-tree") == original and Path("staged").read_text() == "also unrelated"
assert git("rev-parse", "HEAD") == three.head
assert git("show", "-s", "--format=%an <%ae>", result) == "Test Integration <local@example.invalid>"
rejected(lambda: combine(git, base, (one, SimpleNamespace(head=two.head, paths=("wrong",))), *identity))
rejected(lambda: combine(git, one.head, parts, *identity))
rejected(lambda: validate((one, one), *identity))
rejected(lambda: validate(parts, "Test\nName", identity[1]))
for path in ("src/one", "SRC/ONE", "src", "old/conflict"):
    rejected(lambda: validate((one, SimpleNamespace(head=two.head, paths=(path,))), *identity))
print("ok - exact merged contents, stable identity, preserved index and refused conflicts")
PY
