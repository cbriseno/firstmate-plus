#!/usr/bin/env bash
# fm-test-remote.sh - lend behavior-test suites to another machine over SSH.
#
# A machine whose own load slows every suite can run them on a second host.
# bin/fm-test-run.sh uses this when <config>/test-remote, or this user's
# ${XDG_CONFIG_HOME:-~/.config}/firstmate/test-remote, names one:
#   line 1        the SSH destination, such as tester@host
#   later lines   one extra ssh argument per line, such as -i and a key path
#                 (no spaces inside an argument)
# The runner copies the files Git sees in its checkout (tracked and untracked,
# not ignored) once per run into ~/fm-test-remote/<run-id> on that host, runs
# each eligible suite there in place of a local bash, and removes the copy when
# the run ends; prepare also drops copies a lost run left behind for over a day.
# Remote suites share host test slots with local runs by the SSH account.
# Other host accounts have separate slots. During an upgrade the holder
# also reserves capacity in the old per-CPU pool for the same account.
# A holder process owns each slot, so nothing a suite leaves behind keeps it.
# The copy has the checkout's history, current and default branches and
# remotes too, because suites read older commits, bases and remotes. The host
# keeps one object store, ~/fm-test-remote/.history.git, so each run sends only
# the commits it lacks.
# Uncommitted changes become one commit on top. A checkout whose history
# cannot be sent (no commit yet, shallow, or any Git failure) is copied as a
# one-commit repository instead.
# The host needs bash, git, tar, python3, jq and each suite's own tools. The
# runner decides which suites go. A pass or a failure with a verdict there is
# the suite's result, since tests must hold on any machine; a gate skip or an
# exit without a verdict is repeated locally.
#
# Usage:
#   fm-test-remote.sh prepare <config-file> <root> <run-id>
#   fm-test-remote.sh run <config-file> <run-id> <script relative to root>
#   fm-test-remote.sh lint <config-file> <run-id> [fm-lint.sh argument]...
#   fm-test-remote.sh cleanup <config-file> <run-id>
# A suite stopped here stops there: its remote process group is killed when
# this wrapper's input pipe to ssh closes, which happens when this wrapper ends.
set -u

die() { printf 'fm-test-remote: %s\n' "$*" >&2; exit 2; }

DEST=''
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=4)
read_config() {  # <config-file>
  local line first=1
  [ -f "$1" ] && [ ! -L "$1" ] || die "no remote test host in $1"
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    if [ "$first" -eq 1 ]; then DEST=$line; first=0; else SSH+=("$line"); fi
  done < "$1"
  case "$DEST" in ''|-*|*[[:space:]]*) die "invalid destination in $1" ;; esac
}

# One POSIX single-quoted word, so any login shell on the host reads it back.
q() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }

# The attachment owns these control messages on SSH stderr. Suite stdout and
# stderr share stdout, so buffered, partial or silent suite output cannot
# obscure a lifecycle message. The local mtime avoids comparing host clocks.
record_phase() {
  local phase_file=$1 line phase previous=connecting
  # This reader runs on the sender. These identifiers stay here. Reuse the
  # suite's clock only for actual transitions, never for the five-second pulse.
  local timing=0 _FM_FLOW_OPERATION=suite _FM_FLOW_STAGE=remote-connect
  local _FM_FLOW_TASK=${FM_LOAD_ROOT_TASK:-${FM_TASK_ID:-}}
  local _FM_FLOW_RUN _FM_FLOW_START _FM_FLOW_LAST _FM_FLOW_ITEM _FM_FLOW_HASH
  [ "${action:-}" != lint ] || _FM_FLOW_OPERATION=remote-lint
  # shellcheck source=bin/fm-diag.sh
  if [ -n "${FM_TEST_TRACE:-}" ] && IFS=' ' read -r _FM_FLOW_RUN _FM_FLOW_START _FM_FLOW_LAST _FM_FLOW_ITEM _FM_FLOW_HASH <<<"$FM_TEST_TRACE" &&
    [[ $_FM_FLOW_RUN =~ ^f[0-9]+-[0-9]+-[0-9]+$ ]] &&
    [[ $_FM_FLOW_START =~ ^[1-9][0-9]{0,14}$ && $_FM_FLOW_LAST =~ ^[1-9][0-9]{0,14}$ ]] &&
    . "${BASH_SOURCE[0]%/*}/fm-diag.sh" 2>/dev/null; then
    timing=1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    if [ "${action:-}" = lint ]; then
      # Preserve the complete verdict stream, including the pin line the
      # sender requires before treating findings as a completed analysis.
      printf '%s\n' "$line" >&2
      case "$line" in
        'firstmate governor: lint waiting ('*')'|'fm-lint.sh: waiting for host ShellCheck lock;'*)
          [ "$previous" = connecting ] || continue
          line='FM_TEST_PHASE queued' ;;
        'fm-lint.sh: ShellCheck '*' (pinned '*')') line='FM_TEST_PHASE admitted' ;;
        *) continue ;;
      esac
    fi
    case "$line" in
      'FM_TEST_PHASE queued'|'FM_TEST_PHASE admitted'|'FM_TEST_PHASE finished')
        phase=${line#FM_TEST_PHASE }
        if [ "$phase" != "$previous" ]; then
          if [ "${FM_TEST_PHASE_TIMING:-}" = 1 ]; then
            : >> "$phase_file.$phase" || :
          fi
          printf '%s\n' "$phase" >"$phase_file.since"
          previous=$phase
          if [ "$timing" = 1 ]; then
            case "$phase" in
              queued) fm_diag_flow_step remote-queue 2>/dev/null || : ;;
              admitted) fm_diag_flow_step remote-run 2>/dev/null || : ;;
              finished) fm_diag_flow_step remote-return 2>/dev/null || : ;;
            esac
          fi
        fi
        printf '%s\n' "$phase" >"$phase_file" ;;
      *) printf '%s\n' "$line" >&2 ;;
    esac
  done
}

# remote <script> [arg...]: run <script> under bash -c on the host.
remote() {
  local command
  command="bash -c $(q "$1") fm-test-remote"
  shift
  for argument in "$@"; do command="$command $(q "$argument")"; done
  if [ -n "${FM_TEST_REMOTE_PHASE_FILE:-}" ]; then
    # The reader must not inherit the attachment writer or delay SSH EOF on
    # cancellation. The wrapper remains the sole writer to the FIFO.
    "${SSH[@]}" "$DEST" "$command" 2> >(record_phase "$FM_TEST_REMOTE_PHASE_FILE" 6>&- 4<&-)
  else
    "${SSH[@]}" "$DEST" "$command"
  fi
}

# Run <command> in the run's copy until it ends or this wrapper does. ssh
# reads a pipe only this wrapper writes, so the remote side sees end of input
# exactly when this wrapper ends, however it ends, and stops the command.
remote_attached() {  # <run-id> <run|lint> <command>...
  local fifo
  fifo=$(mktemp -u "${TMPDIR:-/tmp}/fm-test-remote.XXXXXX") || exit 2
  mkfifo -m 600 "$fifo" || exit 2
  exec 5<>"$fifo"
  # shellcheck disable=SC2094 # ssh reads the fifo; only this wrapper writes it.
  exec 4<"$fifo" 6>"$fifo"
  exec 5>&-
  rm -f "$fifo"
  # shellcheck disable=SC2016 # Expanded by the remote shell.
  remote '
    cd "$HOME/fm-test-remote/$1" || exit 97
    . tests/git-config-helpers.sh || exit 97
    scope=
    if [ "$2" = run ]; then
      # Read only the receiver policy. Never forward a sender CPU mask or
      # expose an operator directory to the suite.
      FM_RECEIVER_RESERVE=
      if [ -f bin/fm_background.py ] && [ -f bin/fm_governor.py ]; then
        FM_RECEIVER_RESERVE=$(python3 -B bin/fm_background.py --receiver 2>/dev/null) || FM_RECEIVER_RESERVE=
      fi
      export FM_RECEIVER_RESERVE
      . tests/fm-test-home.sh || exit 97
      scope=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-suite.XXXXXX") || exit 97
      trap '"'"'rm -rf -- "$scope"'"'"' EXIT
      fm_test_home_init "$PWD" "$scope" || exit 97
    fi
    kind=$2
    set -m
    if [ "$kind" = lint ]; then
      limit=$3
      shift 3
      set -- bash -c '"'"'. bin/fm-timeout-lib.sh; fm_exec_timed "$@"'"'"' fm-remote-lint "$limit" 5 "$@"
    else
      shift 2
    fi
    "$@" < /dev/null &
    suite=$!
    { while IFS= read -r _; do :; done; kill -TERM -- "-$suite" 2>/dev/null; } &
    watch=$!
    wait "$suite"
    rc=$?
    kill "$watch" 2>/dev/null
    if [ -n "$scope" ] && [ -s "$scope/escape" ]; then
      cat "$scope/escape"
      exit 1
    fi
    exit "$rc"
  ' "$@" <&4 6>&-
}

# Admit through the same holder and capacity calculation as a local runner.
# shellcheck disable=SC2016 # Python source, passed to the host as one argument.
ADMIT='
import os, signal, subprocess, sys, tempfile, time
slots, monitored, local_room, publication = sys.argv[1:5]
reserve = os.environ.pop("FM_RECEIVER_RESERVE", "")
prefix = []
if reserve in ("one", "half"):
    import runpy
    prefix = runpy.run_path("bin/fm_background.py")["apply"](reserve)
try:
    if local_room == "yes" and os.getloadavg()[0] > 2 * (os.cpu_count() or 1):
        sys.exit(98)
except (OSError, AttributeError):
    pass
interval = 5

def report(phase):
    if monitored == "yes":
        print("FM_TEST_PHASE", phase, file=sys.stderr, flush=True)

def pulse(_signum, _frame):
    report("admitted")
    signal.alarm(interval)

with tempfile.TemporaryDirectory(prefix="fm-remote-admit-") as tmp:
    ready = os.path.join(tmp, "ready")
    env = os.environ.copy()
    env["FM_TEST_OWNER"] = "remote:" + os.getcwd()
    env.pop("FM_TEST_LAUNCHER", None)
    env.pop("FM_TEST_SLOT_TOKEN", None)
    parent = str(os.getpid())
    holder = subprocess.Popen([sys.executable, "-B", "bin/fm_test_slots.py", slots,
                               ready, os.path.join(tmp, "notice"), parent, parent, "0", ".."],
                              env=dict(env, FM_TEST_PUBLISH=publication),
                              stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL)
    try:
        next_report = 0
        while not os.path.exists(ready):
            if holder.poll() is not None:
                sys.exit(97)
            if time.monotonic() >= next_report:
                report("queued")
                next_report = time.monotonic() + interval
            time.sleep(0.1)
        report("admitted")
        env["FM_TEST_HOST_LOCKED"] = "1"
        env["FM_TEST_SLOT_TOKEN"] = ready
        child = subprocess.Popen(prefix + sys.argv[5:], env=env,
                                 stderr=subprocess.STDOUT if monitored == "yes" else None)
        if monitored == "yes":
            signal.signal(signal.SIGALRM, pulse)
            signal.alarm(interval)
        try:
            code = child.wait()
        finally:
            signal.alarm(0)
        report("finished")
        sys.exit(128 - code if code < 0 else code)
    finally:
        holder.terminate()
        holder.wait()
'

check_run_id() {
  case "$1" in ''|*[!A-Za-z0-9._-]*|.*) die "invalid run id: $1" ;; esac
}

# The default branches a suite may compare with, as a checkout holds them.
BASE_REFS='refs/heads/main refs/heads/master refs/remotes/origin/main refs/remotes/origin/master'

# send_history <root> <commit> [ref...]: make the host's object store hold
# <commit> and each ref's commit, sending only what the store lacks. Fails,
# changing nothing local, when the history cannot be sent; the copy is then a
# one-commit repository.
send_history() {
  local known tip have=() bundle rc root=$1 commit=$2
  shift 2
  # shellcheck disable=SC2016 # Expanded by the remote shell.
  known=$(remote '
    store="$HOME/fm-test-remote/.history.git"
    [ -d "$store" ] || git init -q --bare "$store" 2>/dev/null || [ -d "$store" ] || exit 1
    git -C "$store" for-each-ref --format="%(objectname)" refs/fm/
  ' < /dev/null) || return 1
  for tip in $known; do
    case "$tip" in *[!0-9a-f]*) continue ;; esac
    git -C "$root" cat-file -e "$tip^{commit}" 2>/dev/null && have+=("^$tip")
  done
  # The store already holds this history.
  [ -n "$(git -C "$root" rev-list -n 1 "$commit" "$@" ${have[@]+"${have[@]}"})" ] || return 0
  bundle=$(mktemp "${TMPDIR:-/tmp}/fm-test-remote-history.XXXXXX") || return 1
  # A bundle carries refs, not bare commits; the host checks each commit.
  if git -C "$root" bundle create "$bundle" HEAD "$@" ${have[@]+"${have[@]}"} >/dev/null 2>&1; then
    # shellcheck disable=SC2016 # Expanded by the remote shell.
    remote '
      store="$HOME/fm-test-remote/.history.git"
      incoming=$(mktemp "$store/incoming.XXXXXX") || exit 1
      prefix="refs/fm/incoming-${incoming##*.}"
      trap '"'"'rm -f "$incoming"; git -C "$store" for-each-ref --format="%(refname)" "$prefix/" |
        while IFS= read -r ref; do git -C "$store" update-ref -d "$ref"; done'"'"' EXIT
      cat > "$incoming" || exit 1
      # Fetch whichever refs the bundle names: one already held is left out.
      specs="" n=0
      for name in $(git -C "$store" bundle list-heads "$incoming" | sed "s/^[0-9a-f]* //"); do
        n=$((n + 1)) specs="$specs +$name:$prefix/$n"
      done
      [ -n "$specs" ] || exit 1
      git -C "$store" fetch -q "$incoming" $specs 2>/dev/null || exit 1
      for commit in $(git -C "$store" for-each-ref --format="%(objectname)" "$prefix/"); do
        git -C "$store" update-ref "refs/fm/$commit" "$commit" || :
      done
      # Older tips go; their objects stay for copies still using them.
      git -C "$store" for-each-ref --sort=-committerdate --format="%(refname)" refs/fm/ |
        grep -v "^refs/fm/incoming-" | sed -n "33,\$p" |
        while IFS= read -r old; do git -C "$store" update-ref -d "$old"; done
    ' < "$bundle"
    rc=$?
  else
    rc=1
  fi
  rm -f "$bundle"
  return "$rc"
}

[ "$#" -ge 3 ] || die 'usage: prepare|run|cleanup <config-file> ...'
action=$1 config=$2
shift 2
read_config "$config"

# Inside a governed unit on this machine (a job or local test unit), waiting
# for the host is no local work: a background helper counts this wrapper as
# the unit's nested waiting child until it exits, so the unit holds no heavy
# slot here while the host runs the suite or lint.
case "$action" in
  run|lint)
    if [ -n "${FM_GOVERNOR_UNIT:-}" ] && [ -f "${BASH_SOURCE[0]%/*}/fm-governor.py" ]; then
      python3 -B "${BASH_SOURCE[0]%/*}/fm-governor.py" nest </dev/null >/dev/null 2>&1 &
    fi
    ;;
esac

case "$action" in
  prepare)
    [ "$#" -eq 2 ] || die 'usage: prepare <config-file> <root> <run-id>'
    root=$1 run=$2
    check_run_id "$run"
    [ -d "$root/bin" ] && [ -d "$root/tests" ] || die "not a Firstmate checkout: $root"
    head='' branch='' bases='' base_refs=() remotes=()
    for ref in $BASE_REFS; do
      commit=$(git -C "$root" rev-parse -q --verify "$ref^{commit}" 2>/dev/null) || continue
      bases="$bases $ref:$commit" base_refs+=("$ref")
    done
    if head=$(git -C "$root" rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null) &&
        [ "$(git -C "$root" rev-parse --is-shallow-repository 2>/dev/null)" = false ] &&
        send_history "$root" "$head" ${base_refs[@]+"${base_refs[@]}"}; then
      branch=$(git -C "$root" symbolic-ref -q --short HEAD 2>/dev/null) || branch=''
      # Remote names and addresses, without any credentials in an address.
      for name in $(git -C "$root" remote 2>/dev/null); do
        url=$(git -C "$root" remote get-url "$name" 2>/dev/null) || continue
        remotes+=("$name" "$(printf '%s' "$url" | sed -E 's#^([A-Za-z][A-Za-z0-9+.-]*://)[^/@]*@#\1#')")
      done
    else
      head='' bases=''
    fi
    # shellcheck disable=SC2016 # Expanded by the remote shell.
    git -C "$root" ls-files -z -co --exclude-standard |
      (cd "$root" && while IFS= read -r -d '' file; do
        [ -e "$file" ] || [ -L "$file" ] && printf '%s\0' "$file"
      done) | tar -C "$root" --null -T - -cf - | remote '
      set -e
      mkdir -p "$HOME/fm-test-remote"
      find "$HOME/fm-test-remote" -mindepth 1 -maxdepth 1 ! -name .history.git ! -name .slots -mmin +1440 \
        -exec rm -rf {} + 2>/dev/null || :
      copy="$HOME/fm-test-remote/$1" store="$HOME/fm-test-remote/.history.git" head=$2 branch=$3 bases=$4
      shift 4
      rm -rf "$copy"
      mkdir "$copy"
      tar -C "$copy" -xf -
      cd "$copy"
      git init -q
      if [ -n "$head" ] && git -C "$store" cat-file -e "$head^{commit}" 2>/dev/null; then
        printf "%s\n" "$store/objects" > .git/objects/info/alternates
        for base in $bases; do
          git check-ref-format "${base%%:*}" && git cat-file -e "${base#*:}^{commit}" 2>/dev/null &&
            git update-ref "${base%%:*}" "${base#*:}" || :
        done
        if [ -n "$branch" ] && git check-ref-format --branch "$branch" >/dev/null 2>&1; then
          git update-ref "refs/heads/$branch" "$head"
          git symbolic-ref HEAD "refs/heads/$branch"
        else
          git update-ref --no-deref HEAD "$head"
        fi
        git read-tree HEAD
        while [ "$#" -ge 2 ]; do git remote add "$1" "$2" 2>/dev/null || :; shift 2; done
      fi
      git add -A
      git diff --cached --quiet HEAD 2>/dev/null ||
        git -c user.name=fm-test-remote -c user.email=fm-test-remote@invalid -c commit.gpgsign=false \
          commit -qm snapshot --no-verify
    ' "$run" "$head" "$branch" "$bases" ${remotes[@]+"${remotes[@]}"}
    ;;
  run)
    [ "$#" -eq 2 ] || die 'usage: run <config-file> <run-id> <script>'
    run=$1 script=$2
    check_run_id "$run"
    case "$script" in tests/*.sh) ;; *) die "not a suite path: $script" ;; esac
    case "$script" in *..*|*[!A-Za-z0-9._/-]*) die "invalid suite path: $script" ;; esac
    # A suite's case selectors (FM_TEST_ONLY, FM_TEST_SUITE_PART, FM_*_CASE
    # and FM_<SUITE>_TEST_<NAME>) reach it here as they would locally. Without them
    # a one-case run ran the whole suite on the host, so callers kept such runs
    # local with FM_TEST_REMOTE=0.
    selectors=()
    # Carry the caller's opt-out across SSH. A sender cannot opt a
    # different host into live tests by setting its own FM_LIVE=1.
    [ "${FM_LIVE:-}" != 0 ] || selectors+=(FM_LIVE=0)
    for name in $(compgen -e | grep -E '^(FM_TEST_ONLY|FM_TEST_SUITE_PART|FM_[A-Z0-9_]+_(CASE|TEST_[A-Z0-9_]+))$'); do
      selectors+=("$name=${!name}")
    done
    monitored=no
    [ -z "${FM_TEST_REMOTE_PHASE_FILE:-}" ] || monitored=yes
    # Keep work in the receiving queue when both machines are busy.
    # A load-based return still has to pass normal local admission.
    helper_dir=${BASH_SOURCE[0]%/*}
    [ "$helper_dir" != "${BASH_SOURCE[0]}" ] || helper_dir=.
    local_room=$(python3 -B "$helper_dir/fm_test_slots.py" --local-fallback-room "${FM_TEST_LOCAL_SLOTS:-0}") || local_room=no
    # shellcheck disable=SC2016 # Expanded on the test host.
    remote_attached "$run" run bash -c 'slots=$(bash bin/fm-test-run.sh --host-test-slots) || exit 97; exec python3 -c "$1" "$slots" "$2" "${@:3}"' fm-remote-admit "$ADMIT" "$monitored" "$local_room" \
      "${FM_TEST_PUBLISH:-0}" env ${selectors[@]+"${selectors[@]}"} bash "$script"
    # Finish inside the already parsed case. An installed update while
    # waiting must not make Bash resume at a stale offset in the new file.
    exit "$?"
    ;;
  lint)
    [ "$#" -ge 1 ] || die 'usage: lint <config-file> <run-id> [fm-lint.sh argument]...'
    run=$1
    shift
    check_run_id "$run"
    for argument in "$@"; do
      case "$argument" in /*|*..*) die "invalid lint argument: $argument" ;; esac
    done
    seconds=${FM_LINT_REMOTE_SECONDS:-1200}
    case "$seconds" in ''|0*|*[!0-9]*) seconds=1200 ;; esac
    lint_env=()
    if [ -n "${FM_LINT_SEND_BASE:-}" ]; then
      [[ $FM_LINT_SEND_BASE =~ ^[0-9a-f]{40}$|^[0-9a-f]{64}$ ]] || die 'invalid local lint base'
      lint_env+=("FM_LINT_RECEIVED_BASE=$FM_LINT_SEND_BASE")
    fi
    remote_attached "$run" lint "$seconds" env FM_LINT_REMOTE=0 ${lint_env[@]+"${lint_env[@]}"} bash bin/fm-lint.sh "$@"
    exit "$?"
    ;;
  cleanup)
    [ "$#" -eq 1 ] || die 'usage: cleanup <config-file> <run-id>'
    run=$1
    check_run_id "$run"
    # shellcheck disable=SC2016 # Expanded by the remote shell.
    remote 'rm -rf "$HOME/fm-test-remote/$1"' "$run" < /dev/null
    ;;
  *) die "unknown action: $action" ;;
esac
