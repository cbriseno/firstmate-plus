#!/usr/bin/env bash
# Behavior tests for the generic SSH transport and fixed remote entrypoint.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP_ROOT=$(fm_test_tmproot fm-on)
cleanup() {
  local pid
  if [ -f "$TMP_ROOT/remote-jobs/worker.pid" ]; then
    pid=$(cat "$TMP_ROOT/remote-jobs/worker.pid")
    # Stop the detached Linux supervisor's whole process group and wait for its
    # cleanup before removing the fixture tree.
    # shellcheck source=bin/fm-remote-job-lib.sh
    . "$ROOT/bin/fm-remote-job-lib.sh"
    FM_REMOTE_JOB_STATE="$TMP_ROOT/remote-jobs"
    fm_remote_job_stop_worker_tree "$pid" 2>/dev/null || true
  fi
  fm_test_remove_tree "$TMP_ROOT"
}
trap cleanup EXIT
LOCAL_HOME="$TMP_ROOT/local-home"
REMOTE_ROOT="$TMP_ROOT/remote-root"
REMOTE_HOME="$TMP_ROOT/remote-home"
TOOL_PROBE_LOG="$TMP_ROOT/tool-probe.log"
FAKEBIN=$(fm_fakebin "$TMP_ROOT/fakebin")
SSH_LOG="$TMP_ROOT/ssh.log"
SSH_COUNT="$TMP_ROOT/ssh.count"
ACCOUNT_HOME="$TMP_ROOT/account"
mkdir -p "$LOCAL_HOME/data" "$REMOTE_ROOT/bin" "$REMOTE_HOME" "$ACCOUNT_HOME/.local/bin"
export FM_TEST_LOGIN_HELPER="$ROOT/tests/remote-account-helpers.sh"
# The source receiver resolves tasks through the CLI in the remote account.
for tool in node tasks-axi; do
  location=$(command -v "$tool") || continue
  ln -s "$location" "$ACCOUNT_HOME/.local/bin/$tool" || fail "cannot prepare $tool for the fixture"
done

test_launch_brief_source_refusal() {
  local manifest="$TMP_ROOT/brief-manifest.json" payload="$TMP_ROOT/brief-payload.json" path digest output
  # A historical launch brief has one link after the latest view advances.
  path="data/source-task/launch-brief.$(printf '%064d' 0).md"
  mkdir -p "$LOCAL_HOME/data/source-task" "$REMOTE_HOME/data"
  printf 'Historical launch instructions\n' > "$LOCAL_HOME/$path"
  digest=$(python3 - "$manifest" "$payload" "$path" <<'PY'
import base64
import hashlib
import json
from pathlib import Path
import sys
manifest, payload = map(Path, sys.argv[1:3])
path = sys.argv[3]
batch = dict(recipient='ios', task='existing-task', batch='reviewed')
manifest.write_text(json.dumps(dict(batch, files=[path])))
entry = dict(path=path, content=base64.b64encode(b'Historical launch instructions\n').decode('ascii'))
wire = json.dumps(dict(batch, files=[entry])).encode('ascii')
payload.write_bytes(wire)
print(hashlib.sha256(wire).hexdigest())
PY
  ) || fail "could not build the managed source fixture"
  output=$(FM_HOME="$LOCAL_HOME" FM_DATA_OVERRIDE="$LOCAL_HOME/data" FM_SSH_BIN=false \
    "$ROOT/bin/fm-remote-file.sh" send-task-sources "$manifest" 2>&1) &&
    fail "the sender accepted a historical launch brief"
  assert_contains "$output" 'private or managed source path' "the sender must reject the brief before transport"
  output=$(FM_HOME="$REMOTE_HOME" FM_DATA_OVERRIDE="$REMOTE_HOME/data" \
    "$ROOT/bin/fm-remote-file.sh" receive-task-sources ios existing-task "$digest" < "$payload" 2>&1) &&
    fail "the receiver accepted a historical launch brief"
  assert_contains "$output" 'private or managed source path' "the receiver must independently reject the brief"
  pass "source transfer refuses a single-link historical launch brief at both ends"
}

test_launch_brief_source_refusal
[ "${FM_TEST_ONLY:-}" != test_launch_brief_source_refusal ] || exit 0

printf 'fixture\n' > "$REMOTE_ROOT/AGENTS.md"
cp "$ROOT/bin/fm-remote-entrypoint.sh" "$ROOT/bin/fm-remote-job-lib.sh" \
  "$ROOT/bin/fm-remote-job-worker.sh" "$REMOTE_ROOT/bin/"

cat > "$REMOTE_ROOT/bin/fm-probe-one.sh" <<'SH'
#!/usr/bin/env bash
set -u
out=$1
rc=$2
shift 2
printf '%s\0' "$@" > "$out"
printf 'stdout: %s args\n' "$#"
printf 'stderr: separate\n' >&2
while IFS= read -r line || [ -n "$line" ]; do printf 'stdin: %s\n' "$line"; done
exit "$rc"
SH
cat > "$REMOTE_ROOT/bin/fm-probe-two.sh" <<'SH'
#!/usr/bin/env bash
printf 'home=%s\nroot=%s\nworker=%s\n' "$FM_HOME" "$FM_ROOT_OVERRIDE" "${FM_REMOTE_JOB_ACTIVE:-}"
printf 'account=%s\n' "$HOME"
if [ -n "${TOP_SECRET:-}" ]; then printf 'secret=leaked\n'; else printf 'secret=absent\n'; fi
SH
cat > "$REMOTE_ROOT/bin/fm-probe-path.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$PATH"
SH
cat > "$REMOTE_ROOT/bin/tasks-axi" <<SH
#!/usr/bin/env bash
printf '%s\n' "\${FM_REMOTE_JOB_ACTIVE:-absent}" >> "$TOOL_PROBE_LOG"
case "\${1:-}:\${2:-}" in
  --version:*) printf '0.2.6\n' ;;
  update:--help) printf '%s\n' --archive-body ;;
  mv:--help) printf '%s\n' 'usage: tasks-axi mv <id> [<id>...]' ;;
esac
SH
cp "$ROOT/bin/fm-remote-doctor.sh" "$ROOT/bin/fm-tasks-axi-lib.sh" \
  "$ROOT/bin/fm-remote-herdr-owner-lib.sh" "$ROOT/bin/fm-backend.sh" "$REMOTE_ROOT/bin/"
mkdir -p "$REMOTE_ROOT/bin/backends"
cp "$ROOT/bin/backends/herdr.sh" "$REMOTE_ROOT/bin/backends/herdr.sh"
cat > "$REMOTE_ROOT/bin/fm-mutate.sh" <<'SH'
#!/usr/bin/env bash
printf 'mutation\n' >> "$1"
SH
chmod +x "$REMOTE_ROOT/bin"/*.sh
chmod +x "$REMOTE_ROOT/bin/tasks-axi"
git -C "$REMOTE_ROOT" init -q -b main
git -C "$REMOTE_ROOT" config user.email test@example.com
git -C "$REMOTE_ROOT" config user.name Test
git -C "$REMOTE_ROOT" add AGENTS.md bin
git -C "$REMOTE_ROOT" commit -qm 'tracked remote fixture'

cat > "$FAKEBIN/fake-ssh" <<'SH'
#!/usr/bin/env bash
count=$(cat "$FM_FAKE_SSH_COUNT" 2>/dev/null || echo 0)
count=${count:-0}
printf '%s\n' "$((count + 1))" > "$FM_FAKE_SSH_COUNT"
printf '%s\n' "$*" >> "$FM_FAKE_SSH_LOG"
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) shift 2 ;;
    --) shift; break ;;
    *) exit 90 ;;
  esac
done
host=$1
entry=$2
shift 2
[ "$host" = remote-mac ] || exit 91
[ "$entry" = fm-remote-entrypoint.sh ] || exit 92
. "$FM_TEST_LOGIN_HELPER" || exit 93
fm_test_remote_login "${FM_REMOTE_JOB_STATE_ROOT%/*}/account" || exit 94
case "${FM_FAKE_SSH_MODE:-normal}" in
  unreachable) exit 255 ;;
  ambiguous)
    "$FM_FAKE_REMOTE_ENTRYPOINT" "$@"
    exit 255
    ;;
  lose-batch-receipt)
    if [ "$count" -ne 0 ]; then
      "$FM_FAKE_REMOTE_ENTRYPOINT" "$@" >/dev/null
      exit 255
    fi
    exec "$FM_FAKE_REMOTE_ENTRYPOINT" "$@"
    ;;
  *) exec "$FM_FAKE_REMOTE_ENTRYPOINT" "$@" ;;
esac
SH
chmod +x "$FAKEBIN/fake-ssh"

write_registry() {
  cat > "$LOCAL_HOME/data/secondmates.md" <<EOF
- ios - iOS delivery (host: remote-mac; root: $REMOTE_ROOT; home: $REMOTE_HOME; scope: iOS work; projects: alpha; added 2026-08-02)
EOF
}
write_registry

fm_on() {
  FM_HOME="$LOCAL_HOME" \
  FM_ROOT_OVERRIDE="$REMOTE_ROOT" \
  FM_SSH_BIN="$FAKEBIN/fake-ssh" \
  FM_FAKE_SSH_COUNT="$SSH_COUNT" \
  FM_FAKE_SSH_LOG="$SSH_LOG" \
  FM_FAKE_REMOTE_ENTRYPOINT="$REMOTE_ROOT/bin/fm-remote-entrypoint.sh" \
  FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux \
  FM_REMOTE_JOB_STATE_ROOT="$TMP_ROOT/remote-jobs" \
  "$ROOT/bin/fm-on.sh" "$@"
}

# An assertion failure must finish the suite even when its EXIT cleanup runs.
# Exercise the real first transport case with a deliberately unreachable peer.
if [ "${FM_ON_FAILURE_PROBE:-0}" != 1 ]; then
  python3 - "$ROOT/tests/fm-on.test.sh" <<'PYTEST' || fail "a failing transport case did not terminate promptly"
import os
import subprocess
import sys
import tempfile

env = os.environ.copy()
env.update(FM_ON_FAILURE_PROBE="1", FM_FAKE_SSH_MODE="unreachable")
# A leaked descendant may keep a pipe open after the suite is killed.
with tempfile.TemporaryFile(mode="w+") as output:
    try:
        result = subprocess.run(["bash", sys.argv[1]], env=env, stdout=output,
                                stderr=subprocess.STDOUT, timeout=120, text=True)
    except subprocess.TimeoutExpired:
        sys.exit("failing transport case exceeded 120 seconds")
    output.seek(0)
    captured = output.read()
if result.returncode == 0 or "remote exit status was not preserved" not in captured:
    sys.exit("failing transport case did not report its assertion: " + captured)
PYTEST
  pass "a failing transport case terminates the suite"
fi

# The pre-feature user path had no executable transport at all. The regression
# exercises the adopted public surface end to end through a deterministic SSH
# process boundary rather than checking script source. A payload caller passes
# --stdin explicitly; without it the remote command's stdin is /dev/null.
ARGV_ACTUAL="$REMOTE_HOME/argv.bin"
ARGV_EXPECTED="$TMP_ROOT/argv-expected.bin"
# shellcheck disable=SC2016 # Literal shell-looking argv is the injection probe.
printf '%s\0' 'plain' 'two words' '$(touch /tmp/fm-on-injected)' '' $'line one\nline two' > "$ARGV_EXPECTED"
printf 'payload one\npayload two\n' > "$TMP_ROOT/stdin"
set +e
# shellcheck disable=SC2016 # Literal shell-looking argv is the injection probe.
fm_on --stdin ios fm-probe-one.sh "$ARGV_ACTUAL" 23 \
  'plain' 'two words' '$(touch /tmp/fm-on-injected)' '' $'line one\nline two' \
  < "$TMP_ROOT/stdin" > "$TMP_ROOT/stdout" 2> "$TMP_ROOT/stderr"
rc=$?
set -e
[ "$rc" -eq 23 ] || fail "remote exit status was not preserved (got $rc)"
cmp -s "$ARGV_EXPECTED" "$ARGV_ACTUAL" || fail "remote argv boundaries were not preserved byte-for-byte"
assert_grep 'stdout: 5 args' "$TMP_ROOT/stdout" "remote stdout was not preserved"
assert_grep 'stdin: payload one' "$TMP_ROOT/stdout" "remote stdin was not preserved"
assert_grep 'stdin: payload two' "$TMP_ROOT/stdout" "remote stdin lost its second line"
assert_grep 'stderr: separate' "$TMP_ROOT/stderr" "remote stderr was not preserved separately"
assert_absent /tmp/fm-on-injected "shell-looking argv was interpreted"
pass "fm-on --stdin preserves argv, stdin, stdout, stderr, and exit status without shell interpretation"

# Without --stdin the remote command must see EOF even when the caller's own
# stdin holds bytes: staging captures stdin to EOF, so an open caller stream
# must never reach it by default.
set +e
fm_on ios fm-probe-one.sh "$REMOTE_HOME/argv-default.bin" 0 'default-closed' \
  < "$TMP_ROOT/stdin" > "$TMP_ROOT/stdout-default" 2> "$TMP_ROOT/stderr-default"
rc=$?
set -e
[ "$rc" -eq 0 ] || fail "the default-closed invocation did not preserve exit status (got $rc)"
if grep -q 'stdin:' "$TMP_ROOT/stdout-default"; then
  fail "caller stdin crossed the transport without --stdin: $(cat "$TMP_ROOT/stdout-default")"
fi
pass "fm-on defaults the remote command's stdin to /dev/null"

# A vanished remote peer must become a bounded ssh failure instead of an
# indefinite hang on a half-open TCP connection, so the existing no-result ->
# reconcile re-arm recovery can self-heal without manual intervention. Assert
# this on the real ssh argv the FM_SSH_BIN process seam captured, never on
# fm-on.sh source text.
LAST_SSH_ARGV=$(tail -n 1 "$SSH_LOG")
DEFAULT_INTERVAL=$(printf '%s\n' "$LAST_SSH_ARGV" | grep -oE 'ServerAliveInterval=[0-9]+' | cut -d= -f2)
DEFAULT_COUNT=$(printf '%s\n' "$LAST_SSH_ARGV" | grep -oE 'ServerAliveCountMax=[0-9]+' | cut -d= -f2)
[ -n "$DEFAULT_INTERVAL" ] || fail "the ssh transport did not arm ServerAliveInterval dead-peer detection"
[ -n "$DEFAULT_COUNT" ] || fail "the ssh transport did not arm ServerAliveCountMax dead-peer detection"
[ "$DEFAULT_INTERVAL" -gt 0 ] || fail "ServerAliveInterval was not a positive interval (got $DEFAULT_INTERVAL)"
[ "$DEFAULT_COUNT" -gt 0 ] || fail "ServerAliveCountMax was not a positive count (got $DEFAULT_COUNT)"
DEFAULT_WINDOW=$((DEFAULT_INTERVAL * DEFAULT_COUNT))
[ "$DEFAULT_WINDOW" -le 120 ] \
  || fail "the default dead-peer detection window is not bounded to a sane ceiling (got ${DEFAULT_WINDOW}s = ${DEFAULT_INTERVAL}s x $DEFAULT_COUNT)"
pass "fm-on arms a bounded SSH dead-peer detection window by default (${DEFAULT_INTERVAL}s x $DEFAULT_COUNT = ${DEFAULT_WINDOW}s)"

# A host off the route (another system booted, a firewall dropping packets)
# must fail the call within a bounded connect time, not the kernel's TCP retry.
DEFAULT_CONNECT=$(printf '%s\n' "$LAST_SSH_ARGV" | grep -oE 'ConnectTimeout=[0-9]+' | cut -d= -f2)
[ -n "$DEFAULT_CONNECT" ] && [ "$DEFAULT_CONNECT" -gt 0 ] && [ "$DEFAULT_CONNECT" -le 30 ] ||
  fail "the ssh transport did not bound its connection time (ConnectTimeout=${DEFAULT_CONNECT:-unset})"
pass "fm-on bounds the SSH connection time by default (${DEFAULT_CONNECT}s)"

# Every call shares one connection per host through a private control socket.
assert_contains "$LAST_SSH_ARGV" 'ControlMaster=auto' "fm-on opened a new ssh connection for every call"
CONTROL_DIR=$(printf '%s\n' "$LAST_SSH_ARGV" | grep -oE 'ControlPath=[^ ]+' | cut -d= -f2)
CONTROL_DIR=${CONTROL_DIR%/*}
[ -n "$CONTROL_DIR" ] && [ -d "$CONTROL_DIR" ] && [ -O "$CONTROL_DIR" ] && [ ! -L "$CONTROL_DIR" ] ||
  fail "the ssh control directory is not a private directory of this user (${CONTROL_DIR:-unset})"
: > "$SSH_LOG"
FM_SSH_CONTROL=off fm_on ios fm-probe-two.sh >/dev/null
if grep -q 'ControlMaster' "$SSH_LOG"; then fail "FM_SSH_CONTROL=off still shared the ssh connection"; fi
pass "fm-on shares one ssh connection per host unless FM_SSH_CONTROL=off"

: > "$SSH_LOG"
FM_SSH_ALIVE_INTERVAL=7 FM_SSH_ALIVE_COUNT_MAX=2 FM_SSH_CONNECT_TIMEOUT=4 fm_on ios fm-probe-two.sh >/dev/null
OVERRIDE_ARGV=$(tail -n 1 "$SSH_LOG")
assert_contains "$OVERRIDE_ARGV" 'ConnectTimeout=4' "FM_SSH_CONNECT_TIMEOUT override was not honored on the ssh transport"
assert_contains "$OVERRIDE_ARGV" 'ServerAliveInterval=7' "FM_SSH_ALIVE_INTERVAL override was not honored on the ssh transport"
assert_contains "$OVERRIDE_ARGV" 'ServerAliveCountMax=2' "FM_SSH_ALIVE_COUNT_MAX override was not honored on the ssh transport"
pass "fm-on's dead-peer detection window is env-overridable"

SSH_CALLS_BEFORE_INVALID=$(cat "$SSH_COUNT")
set +e
INVALID_INTERVAL_OUT=$(FM_SSH_ALIVE_INTERVAL=0 fm_on ios fm-probe-two.sh 2>&1)
INVALID_INTERVAL_RC=$?
INVALID_COUNT_OUT=$(FM_SSH_ALIVE_COUNT_MAX=not-a-number fm_on ios fm-probe-two.sh 2>&1)
INVALID_COUNT_RC=$?
set -e
[ "$INVALID_INTERVAL_RC" -eq 1 ] || fail "a zero FM_SSH_ALIVE_INTERVAL was accepted (got exit $INVALID_INTERVAL_RC)"
[ "$INVALID_COUNT_RC" -eq 1 ] || fail "a non-integer FM_SSH_ALIVE_COUNT_MAX was accepted (got exit $INVALID_COUNT_RC)"
assert_contains "$INVALID_INTERVAL_OUT" 'FM_SSH_ALIVE_INTERVAL must be a positive integer' "invalid interval did not explain its constraint"
assert_contains "$INVALID_COUNT_OUT" 'FM_SSH_ALIVE_COUNT_MAX must be a positive integer' "invalid count did not explain its constraint"
[ "$(cat "$SSH_COUNT")" -eq "$SSH_CALLS_BEFORE_INVALID" ] || fail "invalid keepalive configuration launched ssh"
pass "fm-on rejects invalid dead-peer settings before launching ssh"

out=$(TOP_SECRET='must-not-cross' fm_on remote-mac fm-probe-two.sh)
assert_contains "$out" "home=$REMOTE_HOME" "remote FM_HOME was not explicit"
assert_contains "$out" "root=$REMOTE_ROOT" "remote root was not explicit"
assert_contains "$out" 'secret=absent' "the primary ambient environment crossed the transport"
assert_contains "$out" 'worker=1' "the fixed entrypoint executed outside the remote job worker"
assert_contains "$out" "account=$ACCOUNT_HOME" "the remote worker escaped the fixture account"
pass "the fixed entrypoint runs every command in the worker's explicit environment"

# The child PATH is the entrypoint's own composition, so it is asserted on the
# PATH a real child receives rather than on the script that builds it. The
# expectation is rebuilt here from the documented contract - fixed head, the
# package-manager directories that exist on this host, fixed tail - so a host
# with nix, homebrew, or neither exercises both the include and omit directions.
ACCOUNT_USER=$(id -un)
MANAGER_DIRS=(
  "$ACCOUNT_HOME/.asdf/shims"
  "$ACCOUNT_HOME"/.asdf/installs/*/*/bin
  "$ACCOUNT_HOME/.local/share/mise/shims"
  "$ACCOUNT_HOME/.mise/shims"
  "$ACCOUNT_HOME"/.local/share/mise/installs/*/*/bin
  "$ACCOUNT_HOME"/.mise/installs/*/*/bin
)
RESOLVED_DIRS=(
  "$ACCOUNT_HOME/.nix-profile/bin"
  "/etc/profiles/per-user/$ACCOUNT_USER/bin"
  /run/current-system/sw/bin
)
PREFIX_DIRS=(
  /opt/homebrew/bin
  /usr/local/bin
)
DISCOVERED_DIRS=()
OMITTED_DIRS=()
PRESENT_CHECKED=0
ABSENT_CHECKED=0
# fm_remote_job_path_append_if_dir omits a symlinked directory outright, while
# fm_remote_job_path_append_resolved_dir substitutes its physical target and
# still omits the symlink path itself, so each group carries its own helper's
# rule. The loops run in production's append order, because PATH is ordered.
classify_plain_dir() {
  if [ -d "$1" ] && [ ! -L "$1" ]; then
    DISCOVERED_DIRS+=("$1")
    PRESENT_CHECKED=$((PRESENT_CHECKED + 1))
  else
    OMITTED_DIRS+=("$1")
    ABSENT_CHECKED=$((ABSENT_CHECKED + 1))
  fi
}
classify_resolved_dir() {
  local physical
  if [ -d "$1" ] && [ ! -L "$1" ]; then
    DISCOVERED_DIRS+=("$1")
    PRESENT_CHECKED=$((PRESENT_CHECKED + 1))
    return 0
  fi
  OMITTED_DIRS+=("$1")
  physical=$(CDPATH='' cd -- "$1" 2>/dev/null && pwd -P) || physical=
  if [ -d "$physical" ]; then
    DISCOVERED_DIRS+=("$physical")
    PRESENT_CHECKED=$((PRESENT_CHECKED + 1))
  else
    ABSENT_CHECKED=$((ABSENT_CHECKED + 1))
  fi
}
for candidate in "${MANAGER_DIRS[@]}"; do classify_plain_dir "$candidate"; done
for candidate in "${RESOLVED_DIRS[@]}"; do classify_resolved_dir "$candidate"; done
for candidate in "${PREFIX_DIRS[@]}"; do classify_plain_dir "$candidate"; done
EXPECTED_PATH=
expect_dir() {
  case ":$EXPECTED_PATH:" in *":$1:"*) return 0 ;; esac
  EXPECTED_PATH="${EXPECTED_PATH:+$EXPECTED_PATH:}$1"
}
path_has() { case ":$1:" in *":$2:"*) return 0 ;; esac; return 1; }
CHILD_PATH=$(fm_on ios fm-probe-path.sh)
NVM_CHILD_DIRS=()
while IFS= read -r candidate; do
  [ -z "$candidate" ] || NVM_CHILD_DIRS+=("$candidate")
done < <(printf '%s\n' "$CHILD_PATH" | tr ':' '\n' | sed -n "\|^$ACCOUNT_HOME/.nvm/versions/node/[^/]*/bin$|p")
[ "${#NVM_CHILD_DIRS[@]}" -le 1 ] || fail "the child PATH selected more than one nvm version"
expect_dir "$REMOTE_ROOT/bin"
if [ -d "$ACCOUNT_HOME/.local/bin" ] && [ ! -L "$ACCOUNT_HOME/.local/bin" ]; then
  expect_dir "$ACCOUNT_HOME/.local/bin"
fi
for candidate in "${NVM_CHILD_DIRS[@]}"; do expect_dir "$candidate"; done
for candidate in "${DISCOVERED_DIRS[@]}"; do expect_dir "$candidate"; done
for fixed in /usr/bin /bin /usr/sbin /sbin; do expect_dir "$fixed"; done

[ "$CHILD_PATH" = "$EXPECTED_PATH" ] \
  || fail "composed child PATH did not match the portable contract"$'\n'"expected: $EXPECTED_PATH"$'\n'"actual:   $CHILD_PATH"
[ "${CHILD_PATH%%:*}" = "$REMOTE_ROOT/bin" ] || fail "the remote code root's bin was not first on the child PATH"
if [ -d "$ACCOUNT_HOME/.local/bin" ] && [ ! -L "$ACCOUNT_HOME/.local/bin" ]; then
  [ "$(printf '%s' "$CHILD_PATH" | cut -d: -f2)" = "$ACCOUNT_HOME/.local/bin" ] \
    || fail "the account's discovered ~/.local/bin was not second on the child PATH"
else
  path_has "$CHILD_PATH" "$ACCOUNT_HOME/.local/bin" \
    && fail "the account's absent or symlinked ~/.local/bin was added to the child PATH"
fi
case "$CHILD_PATH" in *:/usr/bin:/bin:/usr/sbin:/sbin) ;; *) fail "the child PATH did not end with the portable system tail" ;; esac
DUPES=$(printf '%s\n' "$CHILD_PATH" | tr ':' '\n' | sort | uniq -d)
[ -z "$DUPES" ] || fail "the child PATH repeated entries: $DUPES"
for candidate in "${DISCOVERED_DIRS[@]}"; do
  path_has "$CHILD_PATH" "$candidate" || fail "an existing discovered PATH directory was dropped: $candidate"
done
for candidate in "${OMITTED_DIRS[@]}"; do
  path_has "$CHILD_PATH" "$candidate" && fail "an absent or unresolved PATH directory was added: $candidate"
done
pass "the entrypoint composes a deduplicated discovered child PATH (kept $PRESENT_CHECKED existing, omitted $ABSENT_CHECKED absent)"

WORKER_PID=$(cat "$TMP_ROOT/remote-jobs/worker.pid")
kill -TERM "$WORKER_PID"
for _ in $(seq 1 100); do
  [ ! -f "$TMP_ROOT/remote-jobs/worker.pid" ] && break
  sleep 0.05
done
assert_absent "$TMP_ROOT/remote-jobs/worker.pid" "the worker did not stop for the doctor bootstrap fixture"
set +e
out=$(fm_on ios fm-remote-doctor.sh 2>&1)
set -e
assert_contains "$out" 'check remote-job-worker=fixable:' "read-only doctor did not report the stopped worker"
assert_absent "$TMP_ROOT/remote-jobs/worker.pid" "read-only doctor repaired the stopped worker"
pass "read-only doctor inspects worker gaps over plain SSH without repair"

# The doctor's readiness verdict depends on the host it runs on, which is this
# developer's or runner's real account here, so this transport test asserts only
# what the transport itself owns: the PATH the entrypoint handed the child.
# tests/fm-remote-doctor.test.sh owns the verdict against controlled fixtures.
set +e
out=$(fm_on ios fm-remote-doctor.sh 2>/dev/null)
set -e
assert_contains "$out" "path=$EXPECTED_PATH" "the remote doctor did not report the entrypoint child PATH"
assert_contains "$out" 'entrypoint=yes' "the remote doctor did not detect its entrypoint launch"
assert_contains "$out" 'required git=' "the remote doctor did not report the required tool"
pass "the remote doctor reports the same PATH the entrypoint hands its children"

fm_on ios fm-probe-two.sh >/dev/null
: > "$TOOL_PROBE_LOG"
set +e
out=$(fm_on ios fm-remote-doctor.sh 2>&1)
set -e
assert_contains "$out" 'check remote-job-probe=ok: the remote job worker completed the required-tool probe' \
  "the doctor did not use a completed worker probe for tool readiness"
assert_grep '1' "$TOOL_PROBE_LOG" "the required-tool probe did not execute inside the worker"
assert_not_contains "$(cat "$TOOL_PROBE_LOG")" absent "the bootstrap process probed required tools locally"
pass "the remote doctor derives tool readiness from the installed worker"

DOCTOR_BIN="$TMP_ROOT/doctor-bin"
DOCTOR_HOME="$TMP_ROOT/doctor-home"
mkdir -p "$DOCTOR_BIN" "$DOCTOR_HOME"
ln -sf "$(command -v bash)" "$DOCTOR_BIN/bash"
# Report a non-darwin host so this file keeps testing tool resolution alone and
# never reads or writes the real account's launch agents.
cat > "$DOCTOR_BIN/uname" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = -s ] && { printf 'Linux\n'; exit 0; }
printf 'Linux\n'
SH
chmod +x "$DOCTOR_BIN/uname"
set +e
out=$(HOME="$DOCTOR_HOME" PATH="$DOCTOR_BIN:/usr/bin:/bin:/usr/sbin:/sbin" "$ROOT/bin/fm-remote-doctor.sh" 2>&1)
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "the remote doctor passed with a missing required tool"
assert_contains "$out" 'required herdr=MISSING' "the remote doctor did not mark a missing required tool"
assert_contains "$out" 'required tasks-axi=MISSING' "the remote doctor did not mark every missing required tool"
assert_contains "$out" 'required treehouse=MISSING' "the remote doctor did not mark the missing treehouse"
assert_contains "$out" 'required harness=MISSING' "the remote doctor did not mark the missing harness"
assert_contains "$out" 'required tools do not resolve on the remote runtime PATH:' "the remote doctor did not report missing tools"
assert_contains "$out" 'herdr tasks-axi treehouse harness' "the remote doctor did not list the missing tools"
assert_contains "$out" '.local/bin' "the remote doctor did not offer the wrapper escape hatch"
ln -sf "$(command -v git)" "$DOCTOR_BIN/git"
# The direct doctor fixture needs the complete required tool set. These stubs
# exercise resolution only; the dedicated doctor suite owns worker and Herdr
# lifecycle behavior against controlled launchctl fixtures.
printf '#!/usr/bin/env bash\nexit 0\n' > "$DOCTOR_BIN/jq"
printf '#!/usr/bin/env bash\nprintf "{\\\"server\\\":{\\\"running\\\":false}}\\n"\n' > "$DOCTOR_BIN/herdr"
cat > "$DOCTOR_BIN/tasks-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-}:${2:-}" in
  --version:*) printf '0.2.6\n' ;;
  update:--help) printf '%s\n' --archive-body ;;
  mv:--help) printf '%s\n' 'usage: tasks-axi mv <id> [<id>...]' ;;
esac
SH
printf '#!/usr/bin/env bash\nexit 0\n' > "$DOCTOR_BIN/treehouse"
printf '#!/usr/bin/env bash\nexit 0\n' > "$DOCTOR_BIN/claude"
chmod +x "$DOCTOR_BIN/jq" "$DOCTOR_BIN/herdr" "$DOCTOR_BIN/tasks-axi" "$DOCTOR_BIN/treehouse" "$DOCTOR_BIN/claude"
set +e
out=$(HOME="$DOCTOR_HOME" PATH="$DOCTOR_BIN:/usr/bin:/bin:/usr/sbin:/sbin" "$ROOT/bin/fm-remote-doctor.sh" 2>&1)
rc=$?
set -e
assert_contains "$out" "required git=$DOCTOR_BIN/git" "the remote doctor did not report where the required tool resolved"
doctor_tmux=$(PATH="$DOCTOR_BIN:/usr/bin:/bin:/usr/sbin:/sbin" command -v tmux 2>/dev/null || true)
if [ -n "$doctor_tmux" ]; then
  assert_contains "$out" "optional tmux=$doctor_tmux" "the remote doctor did not report the resolved optional tool"
else
  assert_contains "$out" 'optional tmux=absent' "the remote doctor did not report an absent optional tool"
fi
assert_contains "$out" "required herdr=$DOCTOR_BIN/herdr" "the remote doctor did not require herdr"
assert_contains "$out" "required tasks-axi=$DOCTOR_BIN/tasks-axi" "the remote doctor did not require compatible tasks-axi"
assert_contains "$out" "required treehouse=$DOCTOR_BIN/treehouse" "the remote doctor did not require treehouse"
assert_contains "$out" "required harness=claude:$DOCTOR_BIN/claude" "the remote doctor did not require a verified harness"
assert_not_contains "$out" 'required tools do not resolve' "a resolved required tool was still reported missing"
pass "the remote doctor reports its required runtime tool set and optional tools"

out=$(fm_on ios fm-probe-two.sh)
assert_contains "$out" "home=$REMOTE_HOME" "first dynamic command stopped resolving"
ARGV_TWO="$REMOTE_HOME/argv-two.bin"
printf 'second command\0' > "$TMP_ROOT/argv-two-expected.bin"
fm_on ios fm-probe-one.sh "$ARGV_TWO" 0 'second command' >/dev/null 2>/dev/null
cmp -s "$TMP_ROOT/argv-two-expected.bin" "$ARGV_TWO" || fail "second dynamic command did not execute"
pass "multiple fm-*.sh executables work without a command table"

for bad in '../fm-probe-one.sh' 'fm-probe-one.sh/extra' 'sh' 'fm-../../bin/sh'; do
  if fm_on ios "$bad" >/dev/null 2>&1; then
    fail "unsafe command name was accepted: $bad"
  fi
done
ln -s fm-probe-one.sh "$REMOTE_ROOT/bin/fm-symlink.sh"
if fm_on ios fm-symlink.sh >/dev/null 2>&1; then
  fail "a symlinked command was accepted"
fi
cat > "$REMOTE_ROOT/bin/fm-untracked.sh" <<'SH'
#!/usr/bin/env bash
printf 'untracked command ran\n'
SH
chmod +x "$REMOTE_ROOT/bin/fm-untracked.sh"
GIT_SHADOW_LOG="$TMP_ROOT/git-shadow.log"
cat > "$REMOTE_ROOT/bin/git" <<'SH'
#!/usr/bin/env bash
printf 'consulted\n' >> "$FM_GIT_SHADOW_LOG"
exit 0
SH
chmod +x "$REMOTE_ROOT/bin/git"
FM_GIT_SHADOW_LOG="$GIT_SHADOW_LOG" "$REMOTE_ROOT/bin/git" -C "$REMOTE_ROOT" ls-files --error-unmatch bin/fm-untracked.sh \
  || fail "the checkout-local git shim did not demonstrate that it would authorize the untracked command"
untracked_root_b64=$(printf '%s' "$REMOTE_ROOT" | base64 | tr -d '\n')
untracked_home_b64=$(printf '%s' "$REMOTE_HOME" | base64 | tr -d '\n')
untracked_argv_b64=$(printf '%s\0' fm-untracked.sh | base64 | tr -d '\n')
set +e
out=$(
  # shellcheck source=tests/remote-account-helpers.sh
  . "$FM_TEST_LOGIN_HELPER" && fm_test_remote_login "$ACCOUNT_HOME" || exit 1
  FM_GIT_SHADOW_LOG="$GIT_SHADOW_LOG" FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux \
  FM_REMOTE_JOB_STATE_ROOT="$TMP_ROOT/remote-jobs" "$REMOTE_ROOT/bin/fm-remote-entrypoint.sh" \
  1 "$untracked_root_b64" "$untracked_home_b64" "$untracked_argv_b64" 2>&1)
rc=$?
set -e
if [ "$rc" -eq 0 ]; then
  fail "an untracked fm-*.sh executable was accepted"
fi
assert_contains "$out" 'command is not tracked by the configured remote root' "the untracked command did not fail at tracked-command authorization"
[ "$(wc -l < "$GIT_SHADOW_LOG" | tr -d ' ')" -eq 1 ] \
  || fail "the tracked-command authorization consulted checkout-local git"
pass "tracked-command authorization excludes checkout-local git"

set +e
out=$(
  # shellcheck disable=SC2329 # Exported for indirect use by fm_on.
  command() {
    if [ "${1:-}" = -v ] && [ "${2:-}" = git ]; then return 1; fi
    builtin command "$@"
  }
  export -f command
  fm_on ios fm-remote-doctor.sh 2>&1
)
set -e
assert_contains "$out" 'mode=check' "the trusted doctor could not bootstrap while git was unavailable"
printf '\n' >> "$REMOTE_ROOT/bin/fm-remote-doctor.sh"
set +e
out=$(
  # shellcheck disable=SC2329 # Exported for indirect use by fm_on.
  command() {
    if [ "${1:-}" = -v ] && [ "${2:-}" = git ]; then return 1; fi
    builtin command "$@"
  }
  export -f command
  fm_on ios fm-remote-doctor.sh 2>&1
)
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "an altered doctor bootstrapped without tracked-command validation"
assert_contains "$out" 'doctor does not match the trusted bootstrap identity' \
  "an altered doctor did not fail closed when git was unavailable"
cp "$ROOT/bin/fm-remote-doctor.sh" "$REMOTE_ROOT/bin/fm-remote-doctor.sh"
chmod +x "$REMOTE_ROOT/bin/fm-remote-doctor.sh"
pass "doctor bootstrap remains authenticated when git is unavailable"

if FM_HOME="$LOCAL_HOME" FM_ROOT_OVERRIDE="$REMOTE_ROOT" FM_SSH_BIN="$FAKEBIN/fake-ssh" \
  "$ROOT/bin/fm-on.sh" '-oProxyCommand=bad' fm-probe-two.sh >/dev/null 2>&1; then
  fail "an option-shaped SSH route was accepted"
fi
ssh_before_bad_path=$(cat "$SSH_COUNT")
cat > "$LOCAL_HOME/data/secondmates.md" <<EOF
- ios - iOS delivery (host: remote-mac; root: $REMOTE_ROOT/../remote-root; home: $REMOTE_HOME; scope: iOS work; projects: alpha; added 2026-08-02)
EOF
if fm_on ios fm-probe-two.sh >/dev/null 2>&1; then
  fail "a configured remote root with traversal was accepted"
fi
[ "$(cat "$SSH_COUNT")" -eq "$ssh_before_bad_path" ] || fail "unsafe configured paths reached SSH"
write_registry
pass "transport rejects shell escape, traversal, symlink, and option-injection surfaces"

root_b64=$(printf '%s' "$REMOTE_ROOT" | base64 | tr -d '\n')
home_b64=$(printf '%s' "$REMOTE_HOME" | base64 | tr -d '\n')
argv_b64=$(printf '%s\0' fm-probe-two.sh | base64 | tr -d '\n')
if "$REMOTE_ROOT/bin/fm-remote-entrypoint.sh" 2 "$root_b64" "$home_b64" "$argv_b64" >/dev/null 2>&1; then
  fail "an incompatible transport protocol was accepted"
fi
traversal_root_b64=$(printf '%s' "$REMOTE_ROOT/../remote-root" | base64 | tr -d '\n')
if "$REMOTE_ROOT/bin/fm-remote-entrypoint.sh" 1 "$traversal_root_b64" "$home_b64" "$argv_b64" >/dev/null 2>&1; then
  fail "the fixed entrypoint accepted traversal in the configured root"
fi
pass "the fixed entrypoint refuses incompatible protocols and unsafe roots"

cat >> "$LOCAL_HOME/data/secondmates.md" <<EOF
- build - build delivery (host: remote-mac; root: $REMOTE_ROOT; home: $TMP_ROOT/other-remote-home; scope: build work; projects: beta; added 2026-08-02)
EOF
if fm_on remote-mac fm-probe-two.sh >/dev/null 2>&1; then
  fail "an ambiguous SSH alias was accepted"
fi
out=$(fm_on ios fm-probe-two.sh)
assert_contains "$out" "home=$REMOTE_HOME" "secondmate-id routing broke after alias ambiguity"
write_registry
pass "ambiguous aliases refuse while exact secondmate ids remain routable"

: > "$SSH_COUNT"
set +e
FM_FAKE_SSH_MODE=unreachable fm_on ios fm-mutate.sh "$REMOTE_HOME/mutations" >/dev/null 2>&1
rc=$?
set -e
[ "$rc" -eq 255 ] || fail "unreachable transport did not preserve ssh status 255 (got $rc)"
[ "$(cat "$SSH_COUNT")" -eq 1 ] || fail "unreachable transport was retried"
assert_absent "$REMOTE_HOME/mutations" "unreachable transport ran the mutation"

: > "$SSH_COUNT"
set +e
FM_FAKE_SSH_MODE=ambiguous fm_on ios fm-mutate.sh "$REMOTE_HOME/mutations" >/dev/null 2>&1
rc=$?
set -e
[ "$rc" -eq 255 ] || fail "ambiguous completion did not surface status 255 (got $rc)"
[ "$(cat "$SSH_COUNT")" -eq 1 ] || fail "ambiguous completion was retried"
[ "$(grep -c mutation "$REMOTE_HOME/mutations")" -eq 1 ] || fail "ambiguous mutation did not execute exactly once"
pass "unreachable and ambiguous transport failures are surfaced without retry"

if command -v tasks-axi >/dev/null 2>&1; then
  mkdir -p "$LOCAL_HOME/data/older-task" "$LOCAL_HOME/data/new-task" "$LOCAL_HOME/config" \
    "$REMOTE_HOME/data/existing-task" "$REMOTE_HOME/config"
  cat > "$LOCAL_HOME/data/secondmates.md" <<EOF
- ios - iOS delivery (host: remote-mac; root: $ROOT; home: $REMOTE_HOME; scope: iOS work; projects: alpha; added 2026-08-02)
EOF
  printf 'ios\n' > "$REMOTE_HOME/.fm-secondmate-home"
  cat > "$REMOTE_HOME/data/backlog.md" <<'EOF'
## Queued

- [ ] existing-task - Existing ticket
EOF
  printf 'an existing report\n' > "$REMOTE_HOME/data/existing-task/report.md"
  printf 'historical evidence\n' > "$LOCAL_HOME/data/older-task/evidence.md"
  printf 'metric,value\nexample,5\n' > "$LOCAL_HOME/data/new-task/measurements.csv"
  printf 'only selected artifacts are sent\n' > "$LOCAL_HOME/data/new-task/unlisted.md"
  SOURCE_MANIFEST="$TMP_ROOT/sources.json"
  SOURCE_BATCH="$REMOTE_HOME/data/existing-task/sources/reviewed"
  source_manifest() {
    python3 - "$SOURCE_MANIFEST" "$@" <<'PY'
import json
import sys
path, task, *files = sys.argv[1:]
with open(path, 'w') as stream:
    json.dump(dict(recipient='ios', task=task, batch='reviewed', files=files), stream)
PY
  }
  send_sources() {
    FM_HOME="$LOCAL_HOME" FM_ROOT_OVERRIDE="$ROOT" \
      FM_SSH_BIN="$FAKEBIN/fake-ssh" FM_FAKE_SSH_COUNT="$SSH_COUNT" FM_FAKE_SSH_LOG="$SSH_LOG" \
      FM_FAKE_REMOTE_ENTRYPOINT="$REMOTE_ROOT/bin/fm-remote-entrypoint.sh" \
      FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux FM_REMOTE_JOB_STATE_ROOT="$TMP_ROOT/remote-jobs" \
      "$ROOT/bin/fm-remote-file.sh" send-task-sources "$SOURCE_MANIFEST"
  }
  refuse_sources() {
    local reason=$1
    if send_sources > "$TMP_ROOT/source.out" 2>&1; then
      fail "source transfer accepted invalid input ($reason)"
    fi
    assert_grep "$reason" "$TMP_ROOT/source.out" "source batch refusal did not report: $reason"
    [ -s "$SOURCE_MANIFEST" ] || fail "source transfer removed its request"
  }

  source_manifest existing-task data/older-task/evidence.md data/new-task/measurements.csv
  touch "$LOCAL_HOME/config/local-operation"
  refuse_sources 'remote transport deferred'
  rm -- "$LOCAL_HOME/config/local-operation"
  printf 'other-mate\n' > "$REMOTE_HOME/.fm-secondmate-home"
  : > "$SSH_COUNT"
  refuse_sources 'configured home does not match the recipient'
  [ "$(cat "$SSH_COUNT")" -eq 1 ] || fail "payload was sent after the wrong-home refusal"
  printf 'ios\n' > "$REMOTE_HOME/.fm-secondmate-home"
  source_manifest unknown-task data/older-task/evidence.md
  : > "$SSH_COUNT"
  refuse_sources 'destination task is not registered'
  [ "$(cat "$SSH_COUNT")" -eq 1 ] || fail "payload was sent for an unknown task"
  assert_absent "$REMOTE_HOME/data/unknown-task" "source transfer created an unknown task"
  source_manifest existing-task data/older-task/evidence.md data/new-task/measurements.csv
  : > "$SSH_COUNT"
  rc=0
  FM_FAKE_SSH_MODE=lose-batch-receipt send_sources || rc=$?
  [ "$rc" -eq 255 ] || fail "lost source receipt failed with $rc instead of unknown completion"
  [ "$(cat "$SSH_COUNT")" -eq 2 ] || fail "source transfer retried after losing its receipt"
  out=$(send_sources) || fail "source batch retry failed"
  assert_contains "$out" 'already-received: 2 files' "retry did not recognize the received batch"
  cmp -s "$SOURCE_BATCH/evidence.md" "$LOCAL_HOME/data/older-task/evidence.md" || fail "historical source changed"
  cmp -s "$SOURCE_BATCH/measurements.csv" "$LOCAL_HOME/data/new-task/measurements.csv" || fail "new source changed"
  assert_absent "$SOURCE_BATCH/unlisted.md" "unselected source was copied"
  assert_grep 'an existing report' "$REMOTE_HOME/data/existing-task/report.md" "the task's old report changed"

  printf 'a different version\n' > "$LOCAL_HOME/data/older-task/evidence.md"
  refuse_sources 'batch already exists with different contents'
  assert_grep 'historical evidence' "$SOURCE_BATCH/evidence.md" "conflicting retry overwrote the received source"
  pass "task sources verify the recipient and task, preserve the manifest and reconcile a lost receipt"

  ssh_before_refusals=$(cat "$SSH_COUNT")
  source_manifest existing-task data/../outside.md
  refuse_sources 'source must be a plain path'
  source_manifest existing-task state/host/note.md
  refuse_sources 'source must be a plain path'
  touch "$LOCAL_HOME/data/new-task/private-notes.md"
  source_manifest existing-task data/new-task/private-notes.md
  refuse_sources 'private or managed source path'
  printf '{"visibility":"private","note":"unreleased"}\n' > "$LOCAL_HOME/data/new-task/unlisted.md"
  source_manifest existing-task data/new-task/unlisted.md
  refuse_sources 'source is marked private'
  # Synthetic credential-shaped text. Refusal must not echo it.
  printf 'password: fixture-value-never-printed\n' > "$LOCAL_HOME/data/new-task/unlisted.md"
  refuse_sources 'source contains a credential indicator'
  if grep -q 'fixture-value-never-printed' "$TMP_ROOT/source.out"; then
    fail "source rejection echoed rejected data"
  fi
  ln -s "$LOCAL_HOME/data/older-task/evidence.md" "$LOCAL_HOME/data/new-task/link.md"
  source_manifest existing-task data/new-task/link.md
  refuse_sources 'file #1:'
  ln -s older-task "$LOCAL_HOME/data/linked-task"
  source_manifest existing-task data/linked-task/evidence.md
  refuse_sources 'file #1:'
  ln "$LOCAL_HOME/data/older-task/evidence.md" "$LOCAL_HOME/data/new-task/hardlink.md"
  source_manifest existing-task data/new-task/hardlink.md
  refuse_sources 'exactly one link'
  cp "$LOCAL_HOME/data/new-task/measurements.csv" "$LOCAL_HOME/data/older-task/MEASUREMENTS.CSV"
  source_manifest existing-task data/new-task/measurements.csv data/older-task/MEASUREMENTS.CSV
  refuse_sources 'duplicate destination filename'
  python3 - "$LOCAL_HOME/data/new-task" <<'PY'
from pathlib import Path
import sys
root = Path(sys.argv[1])
for index in range(5):
    (root / f'large-{index}.txt').write_bytes(b'x' * (131073 if index == 0 else 131072))
(root / 'one-more.txt').write_bytes(b'x')
PY
  source_manifest existing-task data/new-task/large-0.txt
  refuse_sources 'per-file byte limit exceeded'
  source_manifest existing-task data/new-task/large-{1,2,3,4}.txt data/new-task/one-more.txt
  refuse_sources 'batch byte limit exceeded'
  [ "$(cat "$SSH_COUNT")" -eq "$ssh_before_refusals" ] || fail "source filtering ran after opening SSH"
  pass "source selection, privacy and size checks reject the whole batch locally"

  DIRECT_WIRE="$TMP_ROOT/direct-source.json"
  direct_wire() {
    python3 - "$DIRECT_WIRE" "$@" <<'PY'
import base64
import hashlib
import json
import sys
path, recipient, task, text = sys.argv[1:]
payload = json.dumps(dict(recipient=recipient, task=task, batch='wire-test', files=[
    dict(path='data/source/evidence.txt', content=base64.b64encode(text.encode()).decode())
])).encode()
with open(path, 'wb') as stream:
    stream.write(payload)
print(hashlib.sha256(payload).hexdigest())
PY
  }
  refuse_wire() {
    if FM_HOME="$REMOTE_HOME" "$ROOT/bin/fm-remote-file.sh" receive-task-sources ios existing-task "$1" \
      < "$DIRECT_WIRE" > "$TMP_ROOT/source.out" 2>&1; then
      fail "receiver accepted invalid input ($2)"
    fi
    assert_grep "$2" "$TMP_ROOT/source.out" "wrong receiver refusal"
    assert_absent "$REMOTE_HOME/data/existing-task/sources/wire-test" "receiver published rejected bytes"
  }
  wire_sha=$(direct_wire ios existing-task 'safe evidence')
  refuse_wire "${wire_sha}0" 'SHA-256 commitment'
  wire_sha=$(direct_wire other-mate existing-task 'safe evidence')
  refuse_wire "$wire_sha" 'addressed to a different recipient'
  wire_sha=$(direct_wire ios existing-task 'password: fixture-value-never-printed')
  refuse_wire "$wire_sha" 'source contains a credential indicator'
  # A renamed directory and symlink at the original destination must not let
  # an otherwise valid payload create files via that ambiguous path.
  mv "$REMOTE_HOME/data/existing-task/sources" "$REMOTE_HOME/previous-sources"
  ln -s "$REMOTE_HOME/previous-sources" "$REMOTE_HOME/data/existing-task/sources"
  wire_sha=$(direct_wire ios existing-task 'safe evidence')
  refuse_wire "$wire_sha" 'error: task source transfer'
  assert_grep 'historical evidence' "$REMOTE_HOME/previous-sources/reviewed/evidence.md" \
    "an unsafe destination attempt changed a previously received batch"
  pass "receiver independently rejects altered, misaddressed, secret-bearing and ambiguous deliveries"
else
  echo "skip: task source flow requires tasks-axi"
fi

echo "ALL TESTS PASSED"
