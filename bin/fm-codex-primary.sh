#!/usr/bin/env bash
# Usage: bin/fm-codex-primary.sh [Codex TUI arguments...]
# Launch from the primary home with ordinary CODEX_HOME and Codex settings.
# The qualified TUI uses its own local app-server for native Stop delivery.
# Explicit remote targets and unsupported clients use the ordinary TUI.
# On upgrade, `resume SESSION_ID` reopens the previous thread with the ordinary
# profile. The legacy binding and pending queue stay intact during selection.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
# shellcheck source=bin/fm-supervision-engine-lib.sh
. "$SCRIPT_DIR/fm-supervision-engine-lib.sh"
root="$(pwd -P)" || exit 1
fm_primary_root_matches "$root" || { echo 'Run the Codex primary from its Firstmate home.' >&2; exit 2; }
exe=$(command -v codex) || exit 127
launch_here=1
cd_next=0
for arg in "$@"; do
  if [ "$cd_next" = 1 ]; then
    [ "$arg" -ef "$root" ] || launch_here=0
    cd_next=0
    continue
  fi
  case "$arg" in
    --remote|--remote=*|--version|-V|--help|-h) exec "$exe" "$@" ;;
    --cd|-C) cd_next=1 ;;
    --cd=*) [ "${arg#--cd=}" -ef "$root" ] || launch_here=0 ;;
    -C?*) [ "${arg#-C}" -ef "$root" ] || launch_here=0 ;;
    --) break ;;
  esac
done
# The first primary can start before local settings have been prepared.
# Supply the native settings to both the terminal and its owned server.
# Caller's explicit arguments follow the defaults and take precedence.
if [ "$launch_here" = 1 ]; then
  doc_bytes=$(fm_primary_document_bytes "$root")
  [ -z "$doc_bytes" ] || set -- -c "project_doc_max_bytes=$doc_bytes" "$@"
  if [ -f "$SCRIPT_DIR/fm-codex-activity.py" ] &&
    setting=$(python3 -B "$SCRIPT_DIR/fm-codex-activity.py" skill-setting "$exe" "$root") &&
    [ -n "$setting" ]; then
    set -- -c "$setting" "$@"
  fi
fi
case "$(uname -s):$("$exe" --version 2>/dev/null)" in
  'Linux:codex-cli 0.172.0'|'Darwin:codex-cli 0.172.0'|'Linux:codex-cli 0.174.0'|'Linux:codex-cli 0.175.0') ;;
  *:'codex-cli 0.164.0')
    echo 'Firstmate keeps pending notices during upgrade. Update to Codex CLI 0.172.0, then restart with bash bin/fm-primary-launch.sh codex.' >&2
    exec "$exe" "$@" ;;
  *) echo 'Firstmate Codex native Stop capability unknown for this client.' >&2; exec "$exe" "$@" ;;
esac
config=${FM_CONFIG_OVERRIDE:-${FM_HOME:-$root}/config}
if fm_supervision_host_enabled "$config" codex; then exec "$exe" "$@"; fi

# Keep the TUI on the caller's terminal while supervising both exact children.
exec python3 -B - "$SCRIPT_DIR" "$exe" "$@" 3<&0 <<'PY'
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, sys.argv[1])
from fm_codex_process import record_selection, remove_selection

exe = os.path.abspath(sys.argv[2])
args = sys.argv[3:]
state = Path(os.environ.get("FM_STATE_OVERRIDE", Path(os.environ.get("FM_HOME", os.getcwd())) / "state"))

# The remote TUI and its server read separate configuration.
# --no-daemon only chooses how a plain TUI starts its own server; Codex 0.175
# refuses it beside --remote, which left every primary relay of 10 Dec
# without a successor.
server_options = []
frontend_args = []
arguments = iter(args)
for arg in arguments:
    if arg == "--":
        frontend_args.extend((arg, *arguments))
        break
    if arg == "--no-daemon":
        continue
    frontend_args.append(arg)
    if arg in ("-c", "--config"):
        value = next(arguments, None)
        if value is not None:
            frontend_args.append(value)
    elif arg.startswith("--config="):
        value = arg.split("=", 1)[1]
    elif arg.startswith("-c"):
        value = arg[2:]
    else:
        continue
    if value is not None:
        server_options.extend(("-c", value))


def interrupted(signum, _frame):
    raise SystemExit(128 + signum)


def stop(child):
    if child is None or child.poll() is not None:
        return
    try:
        child.terminate()
        child.wait(timeout=4)
    except subprocess.TimeoutExpired:
        child.kill()
        child.wait(timeout=2)
    except ProcessLookupError:
        pass


signals = (signal.SIGHUP, signal.SIGINT, signal.SIGTERM)
for number in signals:
    signal.signal(number, interrupted)
with tempfile.TemporaryDirectory(prefix="fm-cn.", dir="/tmp") as temporary:
    sock = Path(temporary).resolve() / "codex.sock"
    endpoint = "unix://" + str(sock)
    env = dict(os.environ, FM_CODEX_NATIVE_ENDPOINT=endpoint, FM_CODEX_NATIVE_EXE=exe)
    server = frontend = selection = None
    try:
        server = subprocess.Popen([exe, "app-server", *server_options, "--listen", endpoint], env=env,
                                  stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                  stderr=subprocess.DEVNULL, start_new_session=True)
        deadline = time.monotonic() + 8
        while server.poll() is None and time.monotonic() < deadline:
            if sock.is_socket():
                selection = record_selection(state, server.pid)
                frontend = subprocess.Popen([exe, "--remote", endpoint, *frontend_args], env=env, stdin=3)
                status = frontend.wait()
                raise SystemExit(status if status >= 0 else 128 - status)
            time.sleep(0.1)
    finally:
        for number in signals:
            signal.signal(number, signal.SIG_IGN)
        try:
            stop(frontend)
        finally:
            try:
                stop(server)
            finally:
                if selection is not None:
                    remove_selection(*selection)
        for number in signals:
            signal.signal(number, signal.SIG_DFL)

print("Firstmate Codex native Stop capability unknown because the local app-server did not start.", file=sys.stderr)
os.dup2(3, 0)
os.close(3)
os.execv(exe, [exe, *args])
PY
