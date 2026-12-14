#!/usr/bin/env bash
# Internal to the locked deferred startup stage. Takes the XDG runtime path.
# An optional config/extensions-source names a trusted checkout for legacy
# runtimes; its installer upgrades a drifted runtime in place before any
# warning. Never use an installation record to select executable code.
set -u

SCRIPT_DIR="${BASH_SOURCE[0]%/*}"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"

config=${FM_CONFIG_OVERRIDE:-$FM_HOME/config}
marker="$STATE/.extensions-runtime-drift"
comparison=$(python3 -I - "$1" "$config/extensions-source" "$FM_HOME" <<'PY'
import json
from pathlib import Path
import re
import subprocess
import sys

runtime, source_setting, home = map(Path, sys.argv[1:])


def upgrade(cli):
    # Only a configured trusted checkout runs its installer, which upgrades in
    # place and refuses a runtime with unknown changes. On 9 Dec both machines
    # ran a relay runtime two fixes behind the checkout until copied by hand.
    try:
        harness = json.loads((runtime / "installation.json").read_text()).get("harness")
    except (OSError, ValueError, AttributeError):
        return False
    if harness not in ("claude", "codex"):
        return False
    result = subprocess.run(
        [sys.executable, "-I", str(cli), "install", "--home", str(home), "--harness", harness],
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60,
    )
    return result.returncode == 0


def check():
    try:
        runtime.lstat()
    except FileNotFoundError:
        return "not_installed"
    if not runtime.is_absolute() or runtime.resolve() != runtime:
        return "source_unavailable"
    if not (runtime / "installation.json").is_file():
        return "source_unavailable"
    try:
        source = Path(source_setting.read_text(encoding="utf-8").strip())
        configured = True
    except FileNotFoundError:
        source, configured = runtime, False
    doctor = source / "bin/fm-extension"
    if not source.is_absolute() or doctor.resolve() != doctor or not doctor.is_file():
        return "source_unavailable"
    status = compare(doctor, configured)
    if configured and status not in ("current", "not_installed") and upgrade(doctor):
        status = compare(doctor, configured)
    return status


def compare(doctor, configured):
    try:
        result = subprocess.run(
            [sys.executable, "-I", str(doctor), "doctor", "--home", str(home)],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            timeout=20, check=True,
        )
    except subprocess.CalledProcessError:
        # A runtime whose files differ from its record makes the doctor refuse.
        return "source_unavailable"
    record = json.loads(result.stdout)
    comparison = record.get("runtime_comparison", {})
    status = comparison.get("status")
    if record.get("installed") is False and status == "not_installed":
        return status
    if record.get("installed") is True:
        # A doctor may compare against the checkout from the last install.
        # A verdict about that checkout cannot establish that the newly
        # configured source is installed. Only its own installer may rebind it.
        if configured and "source" in comparison and comparison["source"] != str(doctor.parent.parent):
            return "source_unavailable"
        if status == "current":
            return status
        fingerprint = comparison.get("fingerprint")
        if (status == "drifted" and comparison.get("code") == "installed_runtime_drift"
                and isinstance(fingerprint, str) and re.fullmatch(r"[0-9a-f]{64}", fingerprint)):
            return fingerprint
    return "source_unavailable"


try:
    print(check())
except (AttributeError, OSError, ValueError, RuntimeError, subprocess.SubprocessError):
    print("source_unavailable")
PY
) || exit 0

# Uncertainty does not rearm a warning. A conclusive recovery or uninstall does.
[ "$comparison" != source_unavailable ] || exit 0
previous=
[ ! -L "$marker" ] || exit 1
if [ -f "$marker" ]; then
  IFS= read -r previous < "$marker" || exit 1
fi
[ "$comparison" != "$previous" ] || exit 0
case "$comparison" in
  current|not_installed)
    [ -z "$previous" ] || rm -f -- "$marker"
    exit
    ;;
esac

language=${FM_LANGUAGE:-}
if [ -z "$language" ] && [ -f "$config/language" ]; then
  IFS= read -r language < "$config/language" || true
fi
case "$language" in
  [Ee][Ss]|[Ee][Ss][-_]*) notice='La instalación de Firstmate Extensions difiere de su copia fuente. Ejecuta el doctor de Extensions y revisa si corresponde reinstalar desde la fuente.' ;;
  *) notice='The installed Firstmate Extensions runtime differs from its source checkout. Run the Extensions doctor and review whether to reinstall from the source.' ;;
esac

# Keep the fingerprint after acknowledgement. If a prior run appended but
# stopped before saving it, reuse the still-pending row under the queue lock.
key="extensions-runtime-drift:$comparison"
fm_lock_acquire_wait_max "$FM_WAKE_QUEUE_LOCK" 5 || exit 1
temporary=
trap 'if [ -n "$temporary" ]; then rm -f -- "$temporary"; fi; fm_lock_release "$FM_WAKE_QUEUE_LOCK"' EXIT
temporary=$(mktemp "$marker.XXXXXX") || exit 1
printf '%s\n' "$comparison" > "$temporary" || exit 1
if ! fm_wake_queued_carries_locked check "$key"; then
  fm_wake_append_locked check "$key" "check: $notice" || exit 1
fi
mv -f -- "$temporary" "$marker"
