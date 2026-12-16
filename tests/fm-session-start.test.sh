#!/usr/bin/env bash
# tests/fm-session-start.test.sh - behavior tests for bin/fm-session-start.sh,
# the single command that collapses SUPERVISOR.md sections 3 (bootstrap) and 5
# (recovery) into one ordered digest.
#
# Coverage:
#   - absent-file markers vs empty-but-present files in the context digest
#   - the lock-refusal read-only path: banner leads, every mutating step is
#     skipped (including bootstrap's seven mutating sweeps, verified by their
#     ABSENCE), the digest still completes
#   - output section ordering: the safety preamble leads unchanged, live fleet
#     state precedes the curated memory a truncated tail may take, and the
#     read-once contract precedes both
#   - context-aware next-step guidance for read-only, AFK, X mode, and normal
#     watcher ownership
#   - status-tail bounding, default and FM_SESSION_START_STATUS_TAIL override
#   - the per-line status-tail cap and its truncation marker
#   - startup backlog composition: done rows dropped, every in-flight/held/
#     blocked row kept whole, the dispatchable queued listing bounded with an
#     exact disclosed remainder
#   - orphan status logs whose task meta has already disappeared
#   - per-task endpoint-liveness lines for a live and a dead recorded target,
#     tmux and herdr both
#   - composition: the script invokes the real fm-lock.sh/fm-bootstrap.sh/
#     fm-wake-drain.sh (their real, distinctive output appears verbatim), it
#     does not reimplement their logic
#   - the deferred startup stage: slow network and inactive current-state reads
#     do not delay the digest, the work still runs and lands durable findings, a
#     network result surfaces exactly once (inline or as a wake, never both), a
#     read-only session declares the checks it skipped, and the tasks-axi
#     compatibility verdict is paid for once per session start
# FM_SESSION_START_CASE=lock-concurrency runs only the session-lock fixture.
# FM_SESSION_START_CASE=fleet-digest isolates the compact recovery projection.
# FM_SESSION_START_CASE=network-auth runs only the deferred authentication cases.
# FM_SESSION_START_CASE=fleet-ledger runs publication defaults and mutation boundaries.
# FM_SESSION_START_CASE=inactive-reconcile-held|inactive-reconcile-wake isolates the deferred scan cases.
# FM_TEST_ONLY runs one named scenario through the local or remote test runner.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

SESSION_START="$ROOT/bin/fm-session-start.sh"
BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
TMP_ROOT=$(fm_test_tmproot fm-session-start-tests)
SESSION_START_TEST_HARNESS_PID=$$
SESSION_START_SECOND_MATE_ID="fmtest-sm-${TMP_ROOT##*.}"
SESSION_START_SECOND_MATE_TMP="/tmp/fm-$SESSION_START_SECOND_MATE_ID"
SESSION_START_HERDR_SECOND_MATE_ID="fmtest-herdr-${TMP_ROOT##*.}"
SESSION_START_HERDR_SECOND_MATE_TMP="/tmp/fm-$SESSION_START_HERDR_SECOND_MATE_ID"
FM_TEST_CLEANUP_DIRS+=("$TMP_ROOT" "$SESSION_START_SECOND_MATE_TMP" "$SESSION_START_HERDR_SECOND_MATE_TMP")
trap fm_test_cleanup EXIT
fm_git_identity fmtest fmtest@example.invalid

# --- world builders ----------------------------------------------------------

# new_world <name>: a real, throwaway git repo on `main` (so the worktree-tangle
# and default-branch checks behave exactly as they do against the real
# firstmate repo) to use as FM_ROOT_OVERRIDE, plus an empty FM_HOME with
# state/, data/, config/, and a fakebin. Echoes "<root-dir>|<home-dir>|<fakebin>".
new_world() {
  local name=$1 w root home fakebin
  w="$TMP_ROOT/$name"
  root="$w/root"
  home="$w/home"
  fakebin="$w/fakebin"
  mkdir -p "$home/state" "$home/data" "$home/config" "$fakebin"
  git init -q -b main "$root"
  git -C "$root" commit -q --allow-empty -m init
  printf '%s|%s|%s\n' "$root" "$home" "$fakebin"
}

# make_fake_toolchain <fakebin>: every tool fm-bootstrap.sh detects, present
# and compatible, so its own detect-only section stays quiet except where a
# test deliberately breaks one. Mirrors fm-bootstrap.test.sh's fixture.
make_fake_toolchain() {
  local fakebin=$1
  fm_fake_exit0 "$fakebin" tmux node chrome-devtools-axi
  fm_fake_version_tool "$fakebin" lavish-axi FM_FAKE_LAVISH_AXI_VERSION 0.1.80
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' '0.1.29'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/gh-axi"
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fakebin/gh"
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = get ] && [ "${2:-}" = --help ]; then
  printf '%s\n' 'Usage: treehouse get [--lease]'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/treehouse"
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' 'no-mistakes version v1.46.0 (fake) 2026-06-27T00:02:18Z'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/no-mistakes"
  printf '%s\n' manual > "${fakebin%/*}/home-placeholder" 2>/dev/null || true
}

# make_fake_tasks_axi_compact <fakebin>: a tasks-axi boundary that answers the
# four group filters the startup listing composes (in-flight, held, blocked
# queued, and the dispatchable ready set) and REFUSES anything the recovery
# listing must never ask for: a body field, an unfiltered whole-backlog listing,
# or done rows. FM_FAKE_TASKS_AXI_READY sizes the ready set so the queued bound
# can be driven past its limit.
make_fake_tasks_axi_compact() {
  local fakebin=$1
  cat > "$fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
set -u
log=${FM_FAKE_TASKS_AXI_LOG:-}
[ -n "$log" ] && printf 'mode=%s %s\n' "${FM_BOOTSTRAP_NETWORK:-none}" "$*" >> "$log"
ready_count=${FM_FAKE_TASKS_AXI_READY:-2}
require_file() {
  case "$*" in *'--file '*) return 0 ;; esac
  printf '%s\n' 'missing explicit backlog file' >&2
  exit 9
}
task_header() {
  printf 'count: %s\n' "$1"
  printf 'tasks[%s]{id,state,kind,repo,title,blocked_by,hold_kind,hold_reason}:\n' "$1"
}
list_help() {
  printf 'help[1]:\n'
  printf '%s\n' '  - Run `tasks-axi show <id> --full` for full notes on a task'
}
case "${1:-}" in
  --version|-v|-V)
    printf '%s\n' '0.2.6'
    exit 0
    ;;
  update)
    if [ "${2:-}" = --help ]; then
      printf '%s\n' 'usage: tasks-axi update <id> [--archive-body]'
      exit 0
    fi
    ;;
  mv)
    if [ "${2:-}" = --help ]; then
      printf '%s\n' 'usage: tasks-axi mv <dest> [<id>...]'
      exit 0
    fi
    ;;
  ready)
    require_file "$@"
    printf 'count: %s\n' "$ready_count"
    printf 'ready[%s]{id,state,kind,repo,title}:\n' "$ready_count"
    i=1
    while [ "$i" -le "$ready_count" ]; do
      printf '  ready-%s,queued,ship,firstmate,Ready item %s\n' "$i" "$i"
      i=$((i + 1))
    done
    printf 'ready_public_followups: 0 delivery-ready obligations\n'
    printf 'help[1]:\n'
    printf '%s\n' '  - Run `tasks-axi start <id>` to dispatch one of these'
    exit 0
    ;;
  list)
    case "$*" in
      *'--fields '*'body'*|*'--fields='*'body'*)
        printf '%s\n' 'unexpected body field requested' >&2
        exit 9
        ;;
    esac
    require_file "$@"
    case "$*" in
      *'--state done'*)
        printf '%s\n' 'startup recovery must never list done rows' >&2
        exit 9
        ;;
      *'--state in_flight'*)
        task_header 1
        printf '%s\n' '  compact-startup,in_flight,ship,firstmate,Compact startup digest,none,captain,captain choice pending'
        ;;
      *'--state held'*)
        task_header 1
        printf '%s\n' '  held-queued,queued,ship,firstmate,Held queued work,none,captain,captain choice pending'
        ;;
      *'--state queued'*'--blocked'*)
        task_header 1
        printf '%s\n' '  blocked-followup,queued,scout,firstmate,Follow compact startup,compact-startup,"-","-"'
        ;;
      *)
        printf '%s\n' 'startup recovery must not request an unfiltered whole-backlog listing' >&2
        exit 9
        ;;
    esac
    list_help
    exit 0
    ;;
esac
exit 1
SH
  chmod +x "$fakebin/tasks-axi"
}

# make_fake_ps_claude <fakebin>: harness_pid()/holder_alive() (fm-lock.sh) walk
# `ps` output looking for a harness command name; this fake reports EVERY
# queried pid as a live `claude` harness unless a stable harness pid is set.
make_fake_ps_claude() {
  local fakebin=$1
  make_fake_ps_harness "$fakebin" claude
}

make_fake_ps_harness() {
  local fakebin=$1 harness=$2
  cat > "$fakebin/ps" <<SH
#!/usr/bin/env bash
set -u
# The ancestry this stub reports defaults to the harness the fixture was built
# for, so a case that builds a pi (or codex) fixture gets pi (or codex) ancestry
# without having to repeat it per run; FM_FAKE_HARNESS still overrides it.
harness=\${FM_FAKE_HARNESS:-$harness}
SH
  cat >> "$fakebin/ps" <<'SH'
pid=
previous=
for argument in "$@"; do
  [ "$previous" = -p ] && pid=$argument
  previous=$argument
done
case "$*" in
  *"-axo pid=,ppid=,comm="*)
    if [ "${FM_FAKE_PS_SHELL_PROCESS:-0}" = 1 ]; then
      printf '%s\n' '4242 1 bash'
    elif [ -z "${FM_FAKE_HARNESS_PID:-}" ]; then
      printf '/usr/local/bin/%s\n' "$harness"
    else
      printf '/bin/bash\n'
    fi
    exit 0
    ;;
  *"comm="*)
    if [ -z "${FM_FAKE_HARNESS_PID:-}" ] || [ "$pid" = "$FM_FAKE_HARNESS_PID" ] \
      || [ "$pid" = "${FM_FAKE_LIVE_HOLDER_PID:-}" ]; then
      printf '/usr/local/bin/%s\n' "$harness"
    else
      printf '/bin/bash\n'
    fi
    exit 0
    ;;
  *"args="*)
    if [ -z "${FM_FAKE_HARNESS_PID:-}" ] || [ "$pid" = "$FM_FAKE_HARNESS_PID" ] \
      || [ "$pid" = "${FM_FAKE_LIVE_HOLDER_PID:-}" ]; then
      printf '%s\n' "$harness"
    else
      printf 'bash\n'
    fi
    exit 0
    ;;
  *"ppid="*)
    [ -n "${FM_FAKE_HARNESS_PID:-}" ] || exit 1
    /bin/ps -o ppid= -p "$pid"
    ;;
esac
exit 1
SH
  chmod +x "$fakebin/ps"
  printf '%s\n' "$harness" > "$fakebin/.harness-name"
}


# make_fake_tmux <fakebin> <live-target>: the window inventory contains only
# the given live target's window.
make_fake_tmux() {
  local fakebin=$1 live=$2 live_window=${2#*:}
  cat > "$fakebin/tmux" <<SH
#!/usr/bin/env bash
set -u
case "\${1:-}" in
  display-message)
    target=""
    prev=""
    for a in "\$@"; do
      [ "\$prev" = "-t" ] && target="\$a"
      prev="\$a"
    done
    [ "\$target" = "$live" ] && { printf '%%1\n'; exit 0; }
    exit 1
    ;;
  list-windows)
    if [ -n "\${FM_FAKE_TMUX_LIST_LOG:-}" ]; then
      printf '%s\n' "\$*" >> "\$FM_FAKE_TMUX_LIST_LOG"
      if [ "\${3:-}" != "=${live%:*}" ]; then
        printf "can't find session: %s\n" "\${3:-}" >&2
        exit 1
      fi
    fi
    printf '%s\n' "$live_window"
    exit 0
    ;;
esac
exit 1
SH
  chmod +x "$fakebin/tmux"
}

# make_fake_tmux_secondmate_recovery <fakebin>: a stateful tmux boundary
# fixture for the real session-start -> bootstrap -> spawn path.
# FM_FAKE_TMUX_MODE selects missing, ambiguous, unreadable, or shell; missing
# reproduces real tmux's active-window fallback while inventory omits the mate.
make_fake_tmux_secondmate_recovery() {
  local fakebin=$1
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
mode=${FM_FAKE_TMUX_MODE:?}
log=${FM_FAKE_TMUX_LOG:?}
spawned=${FM_FAKE_TMUX_SPAWNED:?}
killed=${spawned}.killed
mate_home=${FM_FAKE_SECOND_MATE_HOME:?}
mate_id=${FM_FAKE_SECOND_MATE_ID:?}
mate_window="fm-$mate_id"
case "${1:-}" in
  display-message)
    target=
    format=
    prev=
    for arg in "$@"; do
      [ "$prev" = -t ] && target=$arg
      prev=$arg
      case "$arg" in '#{'*) format=$arg ;; esac
    done
    if [ "${target#%}" != "$target" ]; then
      case "$format" in
        *pane_current_path*) printf '%s\n' "$mate_home" ;;
        *pane_current_command*) printf '%s\n' node ;;
        *) printf '%s\n' "$target" ;;
      esac
      exit 0
    fi
    if [ -e "$spawned" ]; then
      case "$format" in
        *pane_current_command*) printf '%s\n' node ;;
        *) printf '%%1\n' ;;
      esac
      exit 0
    fi
    case "$mode" in
      ambiguous)
        case "$format" in *pane_current_command*) printf '%s\n' node ;; *) printf '%%1\n' ;; esac
        exit 0
        ;;
      shell)
        case "$format" in *pane_current_command*) printf '%s\n' zsh ;; *) printf '%%1\n' ;; esac
        exit 0
        ;;
      missing)
        case "$format" in *pane_current_command*) printf '%s\n' node ;; *) printf '%%fallback\n' ;; esac
        exit 0
        ;;
      unreadable) exit 1 ;;
    esac
    ;;
  list-windows)
    if [ "$mode" = unreadable ] && [ ! -e "$spawned" ] && [ ! -e "$killed" ]; then
      exit 1
    fi
    if [ -e "$spawned" ]; then
      printf '%s\n' "$mate_window"
    elif [ ! -e "$killed" ] && { [ "$mode" = ambiguous ] || [ "$mode" = shell ]; }; then
      printf '%s\n' "$mate_window"
    else
      printf '%s\n' main
    fi
    exit 0
    ;;
  has-session) exit 0 ;;
  kill-window)
    printf '%s\n' "$*" >> "$log"
    : > "$killed"
    exit 0
    ;;
  new-window)
    printf '%s\n' "$*" >> "$log"
    : > "$spawned"
    printf '%%1\n'
    exit 0
    ;;
  set-window-option|send-keys) exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
}

make_fake_herdr_secondmate_recovery() {
  local fakebin=$1
  # The recovery kill now requires the shared named-session lock and an exact
  # focus snapshot. Keep a focused sibling tab so this test's husk close is
  # provably non-workspace-emptying and never needs to signal a fake shell pid.
  cat > "$fakebin/herdr" <<'SH'
#!/usr/bin/env bash
set -u
log=${FM_FAKE_HERDR_LOG:?}
state=${FM_FAKE_HERDR_STATE:?}
mate_id=${FM_FAKE_SECOND_MATE_ID:?}
killed="${state}.killed"
spawned="${state}.spawned"
printf '%s\n' "$*" >> "$log"
case "${1:-} ${2:-}" in
  "status --json")
    printf '%s\n' '{"client":{"protocol":14,"version":"test"},"server":{"running":true}}'
    ;;
  "session list")
    printf '{"sessions":[{"name":"default","running":true,"socket_path":"%s.sock"}]}\n' "$state"
    ;;
  "workspace list")
    printf '{"result":{"workspaces":[{"workspace_id":"ws1","label":"2ndmate-%s","focused":true,"active_tab_id":"t-focus"}]}}\n' "$mate_id"
    ;;
  "tab list")
    if [ -e "$spawned" ]; then
      printf '{"result":{"tabs":[{"tab_id":"t-focus","workspace_id":"ws1","label":"captain","focused":true},{"tab_id":"t-new","workspace_id":"ws1","label":"fm-%s","focused":false}]}}\n' "$mate_id"
    elif [ -e "$killed" ]; then
      printf '%s\n' '{"result":{"tabs":[{"tab_id":"t-focus","workspace_id":"ws1","label":"captain","focused":true}]}}'
    else
      printf '{"result":{"tabs":[{"tab_id":"t-focus","workspace_id":"ws1","label":"captain","focused":true},{"tab_id":"t-old","workspace_id":"ws1","label":"fm-%s","focused":false}]}}\n' "$mate_id"
    fi
    ;;
  "tab create")
    : > "$spawned"
    printf '%s\n' '{"result":{"tab":{"tab_id":"t-new"},"root_pane":{"pane_id":"p-new"}}}'
    ;;
  "pane list")
    if [ -e "$spawned" ]; then
      printf '%s\n' '{"result":{"panes":[{"pane_id":"p-new","tab_id":"t-new"}]}}'
    elif [ ! -e "$killed" ]; then
      printf '%s\n' '{"result":{"panes":[{"pane_id":"p-old","tab_id":"t-old"}]}}'
    else
      printf '%s\n' '{"result":{"panes":[]}}'
    fi
    ;;
  "pane get")
    pane=${3:-}
    if [ "$pane" = p-new ] && [ -e "$spawned" ]; then
      printf '%s\n' '{"result":{"pane":{"pane_id":"p-new","tab_id":"t-new","workspace_id":"ws1"}}}'
    elif [ "$pane" = p-old ] && [ ! -e "$killed" ]; then
      printf '%s\n' '{"result":{"pane":{"pane_id":"p-old","tab_id":"t-old","workspace_id":"ws1"}}}'
    else
      printf '%s\n' '{"error":{"code":"pane_not_found"}}' >&2
      exit 1
    fi
    ;;
  "agent get")
    if [ "${3:-}" = p-new ] && [ -e "$spawned" ]; then
      printf '%s\n' '{"result":{"agent":{"agent_status":"idle"}}}'
    else
      printf '%s\n' '{"error":{"code":"agent_not_found"}}' >&2
      exit 1
    fi
    ;;
  "pane process-info")
    pane=${4:-}
    printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"%s","shell_pid":4242,"foreground_processes":[{"pid":4242,"name":"bash","argv":["bash"],"cmdline":"bash"}]}}}\n' "$pane"
    ;;
  "pane close")
    [ "${3:-}" = p-old ] && : > "$killed"
    ;;
  "pane run"|"pane send-text"|"pane send-keys"|"tab close")
    ;;
  *)
    exit 1
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/herdr"
}

# make_fake_herdr <fakebin> <live-pane> [odd-status-pane]: `herdr pane get
# <pane>` succeeds only for the given pane id - the exact primitive
# fm_backend_target_exists uses for a herdr endpoint liveness read. An
# optional second pane id answers with exit 4, the shape backend probes
# produce for a gone surface without normalising to 1 (jq -e on empty input,
# orca's ok:false, a missing tmux binary). No version/server-start calls: a
# liveness check must never auto-start a server (fm-backend.sh's contract).
make_fake_herdr() {
  local fakebin=$1 live=$2 odd=${3:-}
  cat > "$fakebin/herdr" <<SH
#!/usr/bin/env bash
set -u
if [ "\${1:-}" = pane ] && [ "\${2:-}" = get ]; then
  [ -n "$odd" ] && [ "\${3:-}" = "$odd" ] && exit 4
  [ "\${3:-}" = "$live" ] && exit 0
  exit 1
fi
exit 1
SH
  chmod +x "$fakebin/herdr"
}

# make_fake_herdr_deadly_read <fakebin> <live-pane> <kill-pane>: like
# make_fake_herdr, but `pane get <kill-pane>` KILLs the shell running the
# endpoint read. The read's shell is the fake's grandparent (fm_backend_herdr_cli's
# stderr-capture subshell sits in between), so the fake walks one /proc hop
# above $PPID. This is the digest-death shape: a per-task herdr liveness
# read whose process died mid-read, which used to take the whole
# session-start digest with it.
make_fake_herdr_deadly_read() {
  local fakebin=$1 live=$2 killpane=$3
  cat > "$fakebin/herdr" <<SH
#!/usr/bin/env bash
set -u
if [ "\${1:-}" = pane ] && [ "\${2:-}" = get ]; then
  if [ "\${3:-}" = "$killpane" ]; then
    read_shell=\$(sed 's/^[^)]*) //' /proc/\$PPID/stat 2>/dev/null | awk '{print \$2}')
    kill -KILL "\$read_shell" 2>/dev/null
    exit 0
  fi
  [ "\${3:-}" = "$live" ] && exit 0
  exit 1
fi
exit 1
SH
  chmod +x "$fakebin/herdr"
}

# make_fake_herdr_hanging_read <fakebin> <live-pane> <hang-pane>: like
# make_fake_herdr, but `pane get <hang-pane>` never returns - the backend-CLI
# hang shape the per-task read bound must turn into an error line.
make_fake_herdr_hanging_read() {
  local fakebin=$1 live=$2 hangpane=$3
  cat > "$fakebin/herdr" <<SH
#!/usr/bin/env bash
set -u
if [ "\${1:-}" = pane ] && [ "\${2:-}" = get ]; then
  [ "\${3:-}" = "$hangpane" ] && sleep 300
  [ "\${3:-}" = "$live" ] && exit 0
  exit 1
fi
exit 1
SH
  chmod +x "$fakebin/herdr"
}

# run_session_start <home> <root> <path>
# Drop every harness env marker from bin/fm-harness.sh detect_own so the
# surrounding interactive shell cannot leak past the suite's fake ps harness.
# Markers today: CLAUDECODE (claude), PI_CODING_AGENT plus FM_PI_HARNESS
# (Pi family), GROK_AGENT (grok).
# codex and opencode have no env markers (ancestry only). Without this, a local
# claude/pi/grok session fails cases that pin a different fake harness while CI
# (no ambient markers) still passes.
run_session_start() {
  local home=$1 root=$2 path=$3
  env -u CLAUDECODE FM_HOME="$home" FM_ROOT_OVERRIDE="$root" PATH="$path" "$SESSION_START"
}

run_codex_session_start() {
  run_named_harness_session_start codex "$@"
}

run_named_harness_session_start() {  # <harness> <home> <root> <path> [fm-session-start args...]
  local harness=$1 home=$2 root=$3 path=$4
  shift 4
  env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    FM_FAKE_HARNESS="$harness" FM_FAKE_HARNESS_PID="$SESSION_START_TEST_HARNESS_PID" \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$root" PATH="$path" \
    "$SESSION_START" "$@"
}

# prepare_session_start_secondmate <name>: a throwaway main home and Pi
# secondmate home wired to the real spawn implementation through the fixture
# root. Echoes root|home|fakebin|mate|log|spawned.
prepare_session_start_secondmate() {
  local name=$1 rec root home fakebin w mate log spawned id=$SESSION_START_SECOND_MATE_ID
  rec=$(new_world "$name")
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  w=${root%/root}
  mate="$w/secondmate-$id"
  log="$w/tmux.log"
  spawned="$w/tmux.spawned"
  mkdir -p "$mate/bin" "$mate/data" "$mate/state" "$mate/config" "$mate/projects"
  printf '%s\n' "$id" > "$mate/.fm-secondmate-home"
  printf '# Firstmate\n' > "$mate/AGENTS.md"
  printf 'Second mate charter.\n' > "$mate/data/charter.md"
  printf '%s\n' 'projects/' 'state/' 'data/' 'config/' '.no-mistakes/' > "$mate/.gitignore"
  git -C "$mate" init -q -b main
  git -C "$mate" fetch -q "$root" main
  git -C "$mate" reset -q --hard FETCH_HEAD
  git -C "$mate" config user.name fmtest
  git -C "$mate" config user.email fmtest@example.invalid
  printf '%s\n' '.fm-secondmate-home' 'AGENTS.md' '.gitignore' >> "$mate/.git/info/exclude"
  printf '%s\n' claude > "$home/config/secondmate-harness"
  printf '%s\n' manual > "$home/config/backlog-backend"
  touch "$home/state/.last-watcher-beat"
  {
    printf 'window=firstmate:fm-%s\n' "$id"
    printf 'kind=secondmate\n'
    printf 'harness=claude\n'
    printf 'home=%s\n' "$mate"
  } > "$home/state/$id.meta"
  ln -s "$ROOT/bin" "$root/bin"
  make_fake_toolchain "$fakebin"
  ln -s "$(command -v jq)" "$fakebin/jq"
  make_fake_ps_claude "$fakebin"
  fm_fake_exit0 "$fakebin" claude
  make_fake_tmux_secondmate_recovery "$fakebin"
  : > "$log"
  printf '%s|%s|%s|%s|%s|%s\n' "$root" "$home" "$fakebin" "$mate" "$log" "$spawned"
}

run_session_start_secondmate() {
  local root=$1 home=$2 fakebin=$3 mate=$4 log=$5 spawned=$6 mode=$7
  # Startup now launches the watcher, whose first tick would take each mate's
  # liveness lock; a fresh tick marker keeps this fixture on the session-start sweep.
  mkdir -p "$home/state" && touch "$home/state/.secondmate-liveness-tick"
  TMUX='' FM_STARTUP_NETWORK_TIMEOUT=360 FM_BACKEND=tmux FM_FAKE_TMUX_MODE="$mode" FM_FAKE_TMUX_LOG="$log" \
    FM_FAKE_TMUX_SPAWNED="$spawned" FM_FAKE_SECOND_MATE_HOME="$mate" \
    FM_FAKE_SECOND_MATE_ID="$SESSION_START_SECOND_MATE_ID" \
    FM_FAKE_HARNESS_PID=$$ \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH"
}

prepare_session_start_herdr_secondmate() {
  local name=$1 rec root home fakebin w mate log state id=$SESSION_START_HERDR_SECOND_MATE_ID
  rec=$(new_world "$name")
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  w=${root%/root}
  mate="$w/secondmate-$id"
  log="$w/herdr.log"
  state="$w/herdr.state"
  mkdir -p "$mate/bin" "$mate/data" "$mate/state" "$mate/config" "$mate/projects"
  printf '%s\n' "$id" > "$mate/.fm-secondmate-home"
  printf '# Firstmate\n' > "$mate/AGENTS.md"
  printf 'Second mate charter.\n' > "$mate/data/charter.md"
  printf '%s\n' 'projects/' 'state/' 'data/' 'config/' '.no-mistakes/' > "$mate/.gitignore"
  git -C "$mate" init -q -b main
  git -C "$mate" fetch -q "$root" main
  git -C "$mate" reset -q --hard FETCH_HEAD
  git -C "$mate" config user.name fmtest
  git -C "$mate" config user.email fmtest@example.invalid
  printf '%s\n' '.fm-secondmate-home' 'AGENTS.md' '.gitignore' >> "$mate/.git/info/exclude"
  printf '%s\n' herdr > "$home/config/backend"
  printf '%s\n' claude > "$home/config/secondmate-harness"
  printf '%s\n' manual > "$home/config/backlog-backend"
  touch "$home/state/.last-watcher-beat"
  {
    printf 'window=default:p-old\n'
    printf 'kind=secondmate\n'
    printf 'harness=claude\n'
    printf 'home=%s\n' "$mate"
    printf 'backend=herdr\n'
    printf 'herdr_session=default\n'
    printf 'herdr_workspace_id=ws1\n'
    printf 'herdr_tab_id=t-old\n'
    printf 'herdr_pane_id=p-old\n'
  } > "$home/state/$id.meta"
  ln -s "$ROOT/bin" "$root/bin"
  make_fake_toolchain "$fakebin"
  ln -s "$(command -v jq)" "$fakebin/jq"
  make_fake_ps_claude "$fakebin"
  fm_fake_exit0 "$fakebin" claude
  make_fake_herdr_secondmate_recovery "$fakebin"
  : > "$log"
  printf '%s|%s|%s|%s|%s|%s\n' "$root" "$home" "$fakebin" "$mate" "$log" "$state"
}

run_session_start_herdr_secondmate() {
  local root=$1 home=$2 fakebin=$3 mate=$4 log=$5 state=$6
  FM_STARTUP_NETWORK_TIMEOUT=360 FM_BACKEND=herdr FM_FAKE_PS_SHELL_PROCESS=1 \
    FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_STATE="$state" \
    FM_FAKE_SECOND_MATE_ID="$SESSION_START_HERDR_SECOND_MATE_ID" \
    FM_FAKE_HARNESS_PID=$$ \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH"
}

# wait_for_network_stage <home> <root> [seconds]
# Block until the deferred network stage this home's session start launched has
# published. Only a TEST does this: the digest itself is required never to wait,
# which is exactly why the sweeps it used to run inline have to be re-asserted
# here instead of straight off the digest's own output.
wait_for_network_stage() {
  local home=$1 root=$2 limit=${3:-90}
  FM_HOME="$home" FM_ROOT_OVERRIDE="$root" \
    "$ROOT/bin/fm-startup-network.sh" wait "$limit"
}

wait_for_network_wake() {
  local home=$1 limit=${2:-30} waited=0
  while ! grep -Fq $'check\tstartup-network' "$home/state/.wake-queue" 2>/dev/null \
    && [ "$waited" -lt "$limit" ]; do
    sleep 1
    waited=$((waited + 1))
  done
  grep -Fq $'check\tstartup-network' "$home/state/.wake-queue" 2>/dev/null
}

network_stage_report() {
  local home=$1 root=$2
  FM_HOME="$home" FM_ROOT_OVERRIDE="$root" "$ROOT/bin/fm-startup-network.sh" report
}

hash_file_for_test() {
  local file=$1
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print "sha256:" $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print "sha256:" $1}'
  else
    cksum "$file" | awk '{print "cksum:" $1 ":" $2}'
  fi
}


# --- context digest: absent vs empty vs present -----------------------------

test_fleet_ledger_enabled_on_locked_start() {
  local rec root home fakebin out
  rec=$(new_world fleet-ledger-default)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  ln -s "$(command -v jq)" "$fakebin/jq"
  make_fake_ps_claude "$fakebin"
  printf '# Backlog\n\n## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$root" python3 "$ROOT/bin/fm_work.py" bootstrap \
    | jq -e '.enabled == false' >/dev/null || fail 'fixture does not reproduce disabled Deck events'
  [ ! -e "$home/config/fleet-ledger" ] || fail 'fixture already enables publication'
  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  [ -f "$home/config/fleet-ledger" ] || fail "startup did not enable publication: $out"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$root" python3 "$ROOT/bin/fm_work.py" bootstrap \
    | jq -e '.enabled == true' >/dev/null || fail 'Deck bootstrap still disables events'
  FM_HOME="$home" "$ROOT/bin/fm-fleet-ledger.sh" configuration || fail 'configuration publication failed'
  jq -e --arg home "$home" 'select(.event == "home.configuration" and .home == $home)' \
    "$home/state/fleet-ledger.jsonl" >/dev/null || fail 'enabled producer did not publish configuration'
  # Notes are first discovered after the old home pulls the new release.
  cp "$ROOT/UPGRADING.md" "$root/UPGRADING.md"
  # Use real task ownership, while keeping terminal/network boundaries fake.
  ln -s "$(command -v tasks-axi)" "$fakebin/tasks-axi"
  rm -f "$fakebin/node"
  ln -s "$(command -v node)" "$fakebin/node"
  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_contains "$out" 'UPDATE_ACTIONS:' 'startup did not offer the pulled upgrade'
  [ -s "$home/data/upgrades/offered" ] || fail 'startup did not remember the offer'
  [ ! -e "$home/data/upgrades/applied" ] || fail 'startup applied a migration without acceptance'
  printf 'existing flag contents\n' > "$home/config/fleet-ledger"
  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_not_contains "$out" 'UPDATE_ACTIONS:' 'startup repeated the upgrade question'
  assert_equals 'existing flag contents' "$(cat "$home/config/fleet-ledger")" 'startup overwrote the flag'
  pass 'locked startup enables event publication without manual configuration and preserves existing flags'
}

test_configuration_first_start_and_later_request() {
  local rec root home fakebin out setting
  rec=$(new_world configuration)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  mkdir -p "$root/defaults/config"
  printf 'codex\n' > "$root/defaults/config/crew-harness"
  printf 'es-MX\n' > "$home/config/language"

  out=$(LC_ALL=C FM_LANGUAGE='' run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_contains "$out" 'FIRST CONFIGURATION:' 'first start did not offer configuration'
  assert_contains "$out" 'with the configuration skill' 'startup did not name the configuration skill'
  assert_contains "$out" 'CHAT LANGUAGE: es-MX.' 'local language lost to the locale'
  out=$(LC_ALL=C FM_LANGUAGE='' run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_not_contains "$out" 'FIRST CONFIGURATION:' 'second start repeated the offer'
  assert_contains "$out" 'CHAT LANGUAGE: es-MX.' 'second start lost the local language'

  setting=$(FM_ROOT_OVERRIDE="$root" FM_HOME="$home" FM_LANGUAGE='' \
    python3 -I "$ROOT/bin/fm-configuration.py" show) || fail 'on-demand configuration failed'
  assert_contains "$setting" '"value": "es-MX"' 'on-demand configuration lost the local language'
  assert_contains "$setting" '"value": "codex\n"' 'on-demand configuration lost the distributed harness'
  pass 'startup invites once and on-demand inspection retains existing preferences'
}

test_context_digest_absent_empty_present() {
  local rec root home fakebin out
  rec=$(new_world context-digest)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  ln -s "$(command -v jq)" "$fakebin/jq"
  make_fake_ps_claude "$fakebin"
  rm -f "$fakebin/node"
  ln -s "$(command -v node)" "$fakebin/node"

  printf '%s\n' '- demo [no-mistakes] - a demo project (added 2026-07-01)' > "$home/data/projects.md"
  : > "$home/data/captain.md"
  # secondmates.md, captain-shared.md, and learnings.md deliberately absent

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "data/projects.md" "digest did not label the projects.md section"
  assert_contains "$out" "- demo [no-mistakes] - a demo project (added 2026-07-01)" "digest did not print projects.md content"
  assert_contains "$out" "fm-role: user (default)" "digest did not report the home's firstmate-repository role"

  assert_contains "$out" "data/captain.md" "digest did not label the captain.md section"
  assert_contains "$out" "data/captain-shared.md (shared, main-authoritative, read-only in secondmate homes)" \
    "digest did not label the shared captain section"

  assert_contains "$out" "data/secondmates.md" "digest did not label the secondmates.md section"
  assert_contains "$out" "data/learnings.md" "digest did not label the learnings.md section"

  # Exactly four context ABSENT markers (secondmates.md, captain-shared.md,
  # learnings.md; backlog.md is covered by its own test) - and the
  # present-but-empty captain.md must NOT print ABSENT.
  absent_count=$(printf '%s\n' "$out" | grep -c '^ABSENT$')
  [ "$absent_count" -eq 4 ] || fail "expected 4 ABSENT markers (secondmates.md, captain-shared.md, learnings.md, backlog.md), got $absent_count: $out"

  cap_section=$(printf '%s\n' "$out" | awk '/^data\/captain\.md$/{flag=1;next}/^data\//{flag=0}flag')
  assert_contains "$cap_section" "(present, empty)" "empty-but-present captain.md was not distinguished from ABSENT"

  pass "context digest distinguishes ABSENT, empty-but-present, and populated files"
}

# The incoming primary of a context relay is refused the lock by design; the
# banner names its relay invitation as the one command it must run.
test_lock_refusal_names_the_pending_relay_handoff() {
  local rec root home fakebin holder_pid out record mark
  rec=$(new_world relay-handoff)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  cp "$ROOT/UPGRADING.md" "$root/UPGRADING.md"
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  sleep 300 &
  holder_pid=$!
  printf '%s\n' "$holder_pid" > "$home/state/.lock"
  mark=$home/state/relay-start.Test01
  : > "$mark"
  record=$home/state/relay-launch.dzE6cDEAMAAxAFRlc3Q
  printf 'w9:p9\n%s\nWed Dec  9 01:17:56 2026\ncommand=(cd %s)\n' "$mark" "$home" > "$record"
  out=$(HERDR_PANE_ID=w9:p9 run_session_start "$home" "$root" "$fakebin:$BASE_PATH") || true
  assert_contains "$out" "READ-ONLY SESSION" "the relay successor lost the read-only banner"
  assert_contains "$out" "CONTEXT RELAY: this pane is the incoming primary of state/${record##*/}" "the banner did not name the pending relay"
  assert_contains "$out" "Run the exact command of the relay invitation now, in the foreground" "the banner did not tell the successor to run the invitation"
  out=$(HERDR_PANE_ID=w8:p8 run_session_start "$home" "$root" "$fakebin:$BASE_PATH") || true
  assert_not_contains "$out" "CONTEXT RELAY" "another pane was told it is the relay successor"
  touch -t 202611010000 "$record"
  out=$(HERDR_PANE_ID=w9:p9 run_session_start "$home" "$root" "$fakebin:$BASE_PATH") || true
  assert_not_contains "$out" "CONTEXT RELAY" "a record left by a long-finished relay was named"
  touch "$record"
  printf started > "$mark"
  out=$(HERDR_PANE_ID=w9:p9 run_session_start "$home" "$root" "$fakebin:$BASE_PATH") || true
  assert_not_contains "$out" "CONTEXT RELAY" "a relay whose command already ran was named again"
  rm -f "$mark"
  out=$(HERDR_PANE_ID=w9:p9 run_session_start "$home" "$root" "$fakebin:$BASE_PATH") || true
  assert_not_contains "$out" "CONTEXT RELAY" "a relay with no start marker was named"
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true
  pass "a relay successor refused the lock is told to run its invitation command"
}

# --- lock refusal: read-only path --------------------------------------------

test_lock_refusal_read_only_path() {
  local rec root home fakebin holder_pid out status
  rec=$(new_world lock-refusal)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  cp "$ROOT/UPGRADING.md" "$root/UPGRADING.md"
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"

  # A live secondmate meta with a window pointed at nothing real - if the
  # bootstrap sweep's secondmate_sync ran (a MUTATING step), it would try to
  # fast-forward this "home" and/or report a SECONDMATE_SYNC/NUDGE_SECONDMATES
  # line. Absence of any such line is this test's proof that
  # FM_BOOTSTRAP_DETECT_ONLY=1 actually suppressed the mutating sweep.
  mkdir -p "$home/other-secondmate/state"
  fm_write_secondmate_meta "$home/state/sm-x.meta" "$home/other-secondmate" "firstmate:fm-sm-x" alpha
  append_wake "$home/state" signal sm-x "done: surfaced before refusal" || fail "seed wake failed"
  git -C "$root" checkout -q -B fm/read-only-tangle

  sleep 300 &
  holder_pid=$!
  printf '%s\n' "$holder_pid" > "$home/state/.lock"

  status=0
  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH") || status=$?
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true

  expect_code 0 "$status" "fm-session-start.sh must exit 0 even on a lock refusal"
  [ ! -e "$home/data/upgrades" ] || fail 'read-only startup offered upgrades'
  [ ! -e "$home/config/fleet-ledger" ] || fail 'read-only startup enabled publication'
  assert_contains "$out" "READ-ONLY SESSION" "read-only banner missing on lock refusal"
  assert_contains "$out" "another live firstmate session holds the lock" "read-only banner did not surface fm-lock.sh's own error text"
  assert_contains "$out" "Skipping every mutating step" "read-only banner did not explain what was skipped"
  assert_contains "$out" "skipped (read-only session)" "wake-queue section did not report itself skipped"
  assert_contains "$out" "WATCHER DOWN - SUPERVISION IS OFF" "read-only guard did not surface watcher-liveness alarm"
  assert_contains "$out" "queued wakes pending - left untouched because this session lacks verified fleet-lock ownership" "read-only guard did not leave queued wakes untouched without verified lock ownership"
  assert_contains "$out" "TANGLE: primary checkout on feature branch 'fm/read-only-tangle'" "read-only bootstrap did not surface the tangle diagnostic"
  assert_contains "$out" "read-only session must leave restore work" "read-only tangle diagnostic did not explain restore ownership"
  assert_contains "$out" "Stay read-only: do not arm" "read-only next step did not block direct watcher repair"
  assert_not_contains "$out" "drain them with bin/fm-wake-drain.sh" "read-only guard printed a mutating drain instruction"
  assert_not_contains "$out" "After draining queued wakes" "read-only guard printed a drain-then-rearm instruction"
  assert_not_contains "$out" "run bin/fm-watch-arm.sh" "read-only guard printed a mutating watcher-arm instruction"
  assert_not_contains "$out" "git -C $root checkout main" "read-only bootstrap printed a state-changing checkout remediation"

  # Detect-only bootstrap diagnostics still ran (the fakebin's PATH excludes
  # tasks-axi, so bootstrap's own read-only tool-detection line fires
  # deterministically regardless of what is installed on the test host).
  assert_contains "$out" "MISSING: tasks-axi (install:" "detect-only bootstrap diagnostics did not run on the read-only path"

  # The mutating secondmate sweep must NOT have run: no SECONDMATE_SYNC/
  # NUDGE_SECONDMATES line, and the sowed secondmate meta's target dir is
  # untouched (fm-ff-lib would have tried to fast-forward it otherwise).
  assert_not_contains "$out" "SECONDMATE_SYNC" "mutating secondmate sweep ran during a lock refusal"
  assert_not_contains "$out" "NUDGE_SECONDMATES" "mutating secondmate sweep ran during a lock refusal"

  # The rest of the digest (read-only-safe) still completed.
  assert_contains "$out" "FLEET STATE" "fleet-state digest section missing on the read-only path"
  assert_contains "$out" "NEXT STEP" "closing reminder missing on the read-only path"

  pass "a lock refusal prints a loud read-only banner, skips every mutating step, and still completes the digest"
}

test_lock_write_failure_read_only_path() {
  local rec root home fakebin out status
  rec=$(new_world lock-write-failure)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  append_wake "$home/state" signal task-a "done: must remain queued" || fail "seed wake failed"
  chmod 0500 "$home/state"

  status=0
  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH") || status=$?
  chmod 0700 "$home/state"

  expect_code 0 "$status" "fm-session-start.sh must exit 0 when lock publication fails"
  assert_contains "$out" "cannot write session lock" "lock publication failure was not surfaced"
  assert_contains "$out" "READ-ONLY SESSION" "lock publication failure did not force a read-only session"
  assert_contains "$out" "FLEET LOCK OWNERSHIP WAS NOT VERIFIED" "lock publication failure was misreported as a live holder"
  assert_contains "$out" "lacks verified fleet-lock ownership" "lock publication failure did not explain why queued wakes remain untouched"
  assert_not_contains "$out" "ANOTHER LIVE FIRSTMATE SESSION HOLDS THE FLEET LOCK" "lock publication failure falsely claimed a live lock holder"
  [ -s "$home/state/.wake-queue" ] || fail "lock publication failure allowed the wake queue to mutate"

  pass "session start stays read-only when lock ownership cannot be published"
}

test_trace_context_effective_state_is_frozen_after_lock() {
  local rec root home fakebin out frozen
  rec=$(new_world trace-context-session-state)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  : > "$home/config/trace-context"

  FM_TRACE_CONTEXT=off run_session_start "$home" "$root" "$fakebin:$BASE_PATH" >/dev/null
  [ "$(awk '{print $2}' "$home/state/.trace-context-effective")" = off ] \
    || fail "session start must freeze an env-off override over a present config flag"

  rm "$home/config/trace-context"
  FM_TRACE_CONTEXT=on run_session_start "$home" "$root" "$fakebin:$BASE_PATH" >/dev/null
  [ "$(awk '{print $2}' "$home/state/.trace-context-effective")" = on ] \
    || fail "a new session start must freeze an env-on override over an absent config flag"
  frozen=$(cat "$home/state/.trace-context-effective")

  sleep 300 &
  holder_pid=$!
  printf '%s\n' "$holder_pid" > "$home/state/.lock"
  out=$(FM_TRACE_CONTEXT=off run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true
  assert_contains "$out" "READ-ONLY SESSION" "trace-context refusal fixture did not enter read-only mode"
  [ "$(cat "$home/state/.trace-context-effective")" = "$frozen" ] \
    || fail "a lock-refused session must not mutate the frozen trace-context state"

  pass "locked session start freezes trace context and lock refusal leaves it unchanged"
}

# Wait until <dir> holds <count> entries. Multiple workers poll this at once, so
# the count is a builtin glob rather than a find pipeline (no process per
# poll), and the wait ends early once the directory is gone, the suite has
# died, or FM_TEST_STUB_MAX_BLOCK_SECONDS has passed, so an interrupted run
# cannot leave pollers spinning under init.
lock_concurrency_barrier() {  # <dir> <count>
  local dir=$1 want=$2 start=$SECONDS entries
  while [ -d "$dir" ] && kill -0 "$FM_TEST_SUITE_PID" 2>/dev/null \
    && [ $((SECONDS - start)) -lt "$FM_TEST_STUB_MAX_BLOCK_SECONDS" ]; do
    entries=("$dir"/*)
    [ -e "${entries[0]}" ] || entries=()
    [ "${#entries[@]}" -lt "$want" ] || return 0
    sleep 0.05
  done
  return 1
}

test_session_lock_concurrent_single_winner() {
  local rec root home fakebin ready completed winners pids i pid count fake_parent
  local participants=8 barrier_failed=0
  rec=$(new_world lock-concurrency)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  ready="$home/ready"
  completed="$home/done"
  winners="$home/winners"
  mkdir -p "$ready" "$completed"
  : > "$winners"
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
pid=
previous=
for argument in "$@"; do
  [ "$previous" = -p ] && pid=$argument
  previous=$argument
done
case "$*" in
  *"comm="*)
    if [ -f "$FM_FAKE_LOCK_STATE/harness-$pid" ]; then
      printf '%s\n' /usr/local/bin/claude
    else
      printf '%s\n' /bin/bash
    fi
    ;;
  *"args="*)
    if [ -f "$FM_FAKE_LOCK_STATE/harness-$pid" ]; then
      printf '%s\n' claude
    else
      printf '%s\n' bash
    fi
    ;;
  *"ppid="*)
    # A real process cannot parent itself. End the synthetic Claude run at
    # init instead of spending all sixteen ancestry hops on the same PID.
    if [ "$pid" = "$FM_FAKE_HARNESS_PID" ]; then
      printf '1\n'
    else
      printf '%s\n' "$FM_FAKE_HARNESS_PID"
    fi
    ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fakebin/ps"

  fake_parent=$(FM_FAKE_LOCK_STATE="$home/state" FM_FAKE_HARNESS_PID=$$ \
    "$fakebin/ps" -o ppid= -p "$$")
  [ "$fake_parent" != "$$" ] || fail 'concurrency fixture makes the harness its own parent'

  pids=
  i=1
  while [ "$i" -le "$participants" ]; do
    (
      harness_pid=$(sh -c 'printf "%s\n" "$PPID"')
      : > "$home/state/harness-$harness_pid"
      : > "$ready/$i"
      lock_concurrency_barrier "$ready" "$participants" || exit 1
      if FM_HOME="$home" FM_FAKE_LOCK_STATE="$home/state" \
        FM_FAKE_HARNESS_PID="$harness_pid" PATH="$fakebin:$BASE_PATH" \
        "$ROOT/bin/fm-lock.sh" >/dev/null 2>&1; then
        printf '%s\n' "$harness_pid" >> "$winners"
      fi
      : > "$completed/$i"
      lock_concurrency_barrier "$completed" "$participants" || exit 1
    ) &
    pids="$pids $!"
    i=$((i + 1))
  done
  for pid in $pids; do
    wait "$pid" 2>/dev/null || barrier_failed=1
  done
  [ "$barrier_failed" -eq 0 ] || fail "concurrency fixture did not complete its barriers"
  count=$(awk 'NF { count++ } END { print count + 0 }' "$winners")
  [ "$count" -eq 1 ] || fail "concurrent session-lock acquisition produced $count winners"

  pass "concurrent session-lock acquisition admits exactly one live harness"
}

# --- output ordering ----------------------------------------------------------

# The digest is delivered through a harness that truncates from the TAIL, so
# section order decides what a truncated startup loses. The safety preamble
# still leads, live fleet identity now outranks curated memory, and the
# read-once contract arrives before the payload it governs.
test_output_ordering_diagnostics_lead() {
  local rec root home fakebin out lock_line boot_line wake_line read_once_line
  local context_line fleet_line next_line inventory_line missing_line
  rec=$(new_world ordering)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  # Force a MISSING diagnostic line so the bootstrap section is non-trivial.
  rm -f "$fakebin/node"

  printf 'window=fm-sess:w1\nkind=ship\n' > "$home/state/task-a.meta"
  printf 'Captain memory that may be truncated away safely.\n' > "$home/data/captain.md"

  out=$(run_session_start "$home" "$root" "$fakebin:$(fm_test_base_path_sans "$BASE_PATH" node)")

  lock_line=$(printf '%s\n' "$out" | grep -n '^LOCK$' | head -1 | cut -d: -f1)
  boot_line=$(printf '%s\n' "$out" | grep -n '^BOOTSTRAP$' | head -1 | cut -d: -f1)
  wake_line=$(printf '%s\n' "$out" | grep -n '^WAKE QUEUE$' | head -1 | cut -d: -f1)
  read_once_line=$(printf '%s\n' "$out" | grep -n '^READ-ONCE CONTRACT$' | head -1 | cut -d: -f1)
  context_line=$(printf '%s\n' "$out" | grep -n '^CONTEXT$' | head -1 | cut -d: -f1)
  fleet_line=$(printf '%s\n' "$out" | grep -n '^FLEET STATE$' | head -1 | cut -d: -f1)
  next_line=$(printf '%s\n' "$out" | grep -n '^NEXT STEP$' | head -1 | cut -d: -f1)
  inventory_line=$(printf '%s\n' "$out" | grep -n '^--- task-a ---$' | head -1 | cut -d: -f1)

  if [ -z "$lock_line" ] || [ -z "$boot_line" ] || [ -z "$wake_line" ] \
    || [ -z "$read_once_line" ] || [ -z "$context_line" ] || [ -z "$fleet_line" ] \
    || [ -z "$next_line" ] || [ -z "$inventory_line" ]; then
    fail "one or more section headers missing from digest: $out"
  fi

  # The safety preamble's order is unchanged: mutation authority, then
  # diagnostics, then this turn's work queue, before anything bulky is read.
  [ "$lock_line" -lt "$boot_line" ] || fail "LOCK did not precede BOOTSTRAP"
  [ "$boot_line" -lt "$wake_line" ] || fail "BOOTSTRAP did not precede WAKE QUEUE"
  [ "$wake_line" -lt "$read_once_line" ] || fail "WAKE QUEUE did not precede the read-once contract"

  [ "$read_once_line" -lt "$fleet_line" ] || fail "the read-once contract did not precede FLEET STATE"
  [ "$fleet_line" -lt "$context_line" ] || fail "FLEET STATE did not precede CONTEXT"
  [ "$context_line" -lt "$next_line" ] || fail "CONTEXT did not precede NEXT STEP"

  # The live-task inventory - the record recovery actually depends on - must sit
  # ahead of the curated memory a truncated tail is allowed to take.
  [ "$inventory_line" -lt "$context_line" ] \
    || fail "the live-task inventory was buried behind the curated memory files"
  assert_contains "$out" "Captain memory that may be truncated away safely." \
    "the ordering fixture did not actually print a memory file"

  missing_line=$(printf '%s\n' "$out" | grep -n 'MISSING: node' | head -1 | cut -d: -f1)
  [ -n "$missing_line" ] || fail "MISSING diagnostic did not appear at all"
  [ "$missing_line" -lt "$fleet_line" ] || fail "actionable MISSING diagnostic was buried after the bulk fleet-state digest"

  pass "digest sections are ordered safety-preamble first, live fleet state before curated memory"
}

test_pending_board_results_reach_successor_digest() {
  local rec root home fakebin out
  rec=$(new_world pending-board)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  mkdir -p "$home/state/procevent-inbox"
  printf 'feedback\n' > "$home/state/procevent-inbox/board.1.result"
  printf 'lavish\n' > "$home/state/procevent-inbox/board.1.adapter"
  printf 'feedback\n' > "$home/state/procevent-inbox/board.2.result"
  printf 'lavish\n' > "$home/state/procevent-inbox/board.2.adapter"
  : > "$home/state/procevent-inbox/board.2.handled"
  printf 'https://deck.invalid\n' > "$home/config/deck-url"
  mkdir -p "$home/data/old-report" "$home/data/reviewed-report"
  cat > "$home/data/old-report/presentation.json" <<'JSON'
{"id":"old-report","outcome_occurrence":"occ-old","observed_at":"2020-01-01T00:00:00Z","presentation":{"summary":"Old result","outcome":{"review":"needed"}}}
JSON
  cat > "$home/data/reviewed-report/presentation.json" <<'JSON'
{"id":"reviewed-report","outcome_occurrence":"occ-done","presentation":{"summary":"Reviewed result","outcome":{"review":"done"}}}
JSON
  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_contains "$out" "$home/state/procevent-inbox/board.1.result" "digest omitted pending board"
  assert_not_contains "$out" "$home/state/procevent-inbox/board.2.result" "digest listed handled board"
  assert_contains "$out" 'Old result [old-report] https://deck.invalid/?task=old-report&view=delivery&item=occ-old' "digest omitted the focused Deck link for an old pending result"
  assert_contains "$out" '(1 pending; no age cutoff)' "digest did not state the unbounded pending report count"
  assert_not_contains "$out" 'Reviewed result [reviewed-report' "digest listed a reviewed report"
  pass "successor digest lists unhandled board results and every pending report result"
}

# The contract has to survive tail truncation and stay honest once it precedes
# the sections it governs, so it carries the truncated-stage escape itself.
test_read_once_contract_is_stated_once_before_its_subject() {
  local rec root home fakebin out contract_count
  rec=$(new_world read-once)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "Do NOT re-read any of them after reading this digest" \
    "the read-once contract lost its core instruction"
  assert_contains "$out" "STARTUP TRUNCATED banner named the stage that would have printed it" \
    "the read-once contract does not void itself for a stage that never ran"
  assert_contains "$out" "The READ-ONCE CONTRACT" \
    "the closing reminder does not point back at the contract"

  contract_count=$(printf '%s\n' "$out" | grep -c 'Do NOT re-read any of them')
  [ "$contract_count" -eq 1 ] \
    || fail "the read-once contract is stated $contract_count times instead of once: $out"

  pass "the read-once contract is stated once, ahead of the sources it governs"
}

test_herdr_backend_diagnostics_follow_real_session_start() {
  local mode rec root home fakebin mask out
  for mode in configured autodetected; do
    rec=$(new_world "herdr-$mode")
    IFS='|' read -r root home fakebin <<EOF
$rec
EOF
    make_fake_toolchain "$fakebin"
    make_fake_ps_claude "$fakebin"
    rm -f "$fakebin/tmux"
    fm_fake_exit0 "$fakebin" herdr jq
    printf '%s\n' manual > "$home/config/backlog-backend"
    mask="$home/mask-tmux.bash"
    cat > "$mask" <<'SH'
command() {
  if [ "${1:-}" = -v ] && [ "${2:-}" = tmux ]; then
    return 1
  fi
  builtin command "$@"
}
SH
    if [ "$mode" = configured ]; then
      printf '%s\n' herdr > "$home/config/backend"
      out=$(TMUX='' HERDR_ENV='' BASH_ENV="$mask" run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
      assert_not_contains "$out" "NOTICE: auto-detected herdr runtime" \
        "an explicit Herdr home should not be reported as auto-detected"
    else
      out=$(TMUX='' HERDR_ENV=1 BASH_ENV="$mask" run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
      assert_not_contains "$out" "NOTICE: auto-detected herdr runtime" \
        "session start should keep verified Herdr runtime auto-detection silent"
    fi
    assert_contains "$out" "SESSION START - $home" "the real session-start path did not run in the throwaway home"
    assert_not_contains "$out" "MISSING: tmux" "Herdr session start falsely required masked tmux"
    assert_not_contains "$out" "MISSING: herdr" "Herdr session start missed its available session CLI"
    assert_not_contains "$out" "MISSING: jq" "Herdr session start missed its available JSON dependency"
    assert_not_contains "$out" "MISSING: treehouse" "Herdr session start missed its available worktree provider"
  done
  pass "session start: configured and auto-detected Herdr homes never require tmux"
}

# --- status tail bounding -----------------------------------------------------

test_status_tail_bounding() {
  local rec root home fakebin out
  rec=$(new_world status-tail)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  make_fake_tmux "$fakebin" "fm-sess:live"

  printf 'window=fm-sess:live\nkind=ship\nworktree=%s\ntranscript=full-transcript-only\n' \
    "$home/projects/app" > "$home/state/task-a.meta"
  printf 'working: step 1\nworking: step 2\nworking: step 3\nworking: step 4\nworking: step 5\nworking: step 6\nworking: step 7\n' \
    > "$home/state/task-a.status"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_not_contains "$out" "READ-ONLY SESSION" "fleet recovery projection did not take the lock"
  assert_contains "$out" "working: step 7" "default status tail missing the most recent line"
  assert_not_contains "$out" "working: step 6" "locked digest repeated routine history"
  assert_contains "$out" "worktree=$home/projects/app" "digest lost the recovery worktree"
  assert_contains "$out" "full metadata: $home/state/task-a.meta" "digest lost the full recovery record path"
  assert_not_contains "$out" "full-transcript-only" "digest printed incidental metadata inline"
  assert_contains "$out" "$home/state/task-a.status" "digest did not print the full status log path for a deeper read"
  assert_contains "$out" "a bounded tail of every state/*.status" "read-once contract does not distinguish bounded status tails"

  out=$(FM_SESSION_START_STATUS_TAIL=2 run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_contains "$out" "working: step 7" "FM_SESSION_START_STATUS_TAIL=2 tail missing the most recent line"
  assert_not_contains "$out" "working: step 5" "FM_SESSION_START_STATUS_TAIL=2 did not bound the tail to 2 lines"

  pass "status tail is bounded to the configured line count, with the full log path always printed"
}

# A crewmate writes its own status lines, so nothing upstream bounds their
# length: an observed one ran 865 characters. The tail is a wake-EVENT view
# whose full log path is printed beside it, so a long line is cut, marked, and
# left recoverable rather than allowed to scale the digest with fleet load.
test_status_tail_line_cap() {
  local rec root home fakebin out lede longest capped tail_section
  rec=$(new_world status-line-cap)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  make_fake_tmux "$fakebin" "fm-sess:live"

  lede='needs-decision: [key=cap] pick the rendering strategy'
  printf 'window=fm-sess:live\nkind=ship\n' > "$home/state/task-cap.meta"
  {
    printf '%s' "$lede"
    awk 'BEGIN { while (i++ < 400) printf " padding" }'
    printf '\n'
    printf 'working: short line kept whole\n'
  } > "$home/state/task-cap.status"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "$lede" "the cap discarded the lede that carries the state word and decision key"
  assert_contains "$out" " [truncated]" "an over-long status line was not marked as truncated"
  assert_contains "$out" "working: short line kept whole" "the cap mangled a status line already under it"
  assert_contains "$out" "each capped at 220 characters" "the status tail header does not disclose its per-line cap"
  assert_contains "$out" "$home/state/task-cap.status" "a capped tail dropped the full log path that recovers the rest"

  # Nothing the tail emits may exceed the cap, and the padded line really was
  # long enough to exercise it.
  tail_section=$(printf '%s\n' "$out" | awk '/^status tail \(/ { flag = 1; next } flag && /^$/ { flag = 0 } flag')
  longest=$(printf '%s\n' "$tail_section" | awk '{ if (length($0) > max) max = length($0) } END { print max + 0 }')
  [ "$longest" -le 220 ] || fail "a status tail line ran $longest characters past the 220-character cap"
  capped=$(printf '%s\n' "$tail_section" | grep -c ' \[truncated\]$')
  [ "$capped" -eq 1 ] || fail "expected exactly one truncated tail line, got $capped: $tail_section"

  pass "status tail lines are capped with a truncation marker while the full log stays reachable"
}

test_orphan_status_logs_are_printed() {
  local rec root home fakebin out matched_count orphan_count
  rec=$(new_world orphan-status)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"

  printf 'kind=ship\n' > "$home/state/task-a.meta"
  printf 'working: surfaced once\n' > "$home/state/task-a.status"
  printf 'working: orphan step 1\nworking: orphan step 2\nworking: orphan step 3\nworking: orphan step 4\nworking: orphan step 5\nworking: orphan step 6\n' \
    > "$home/state/task-orphan.status"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "Orphan status logs (state/*.status without matching .meta)" "digest did not label orphan status logs"
  assert_contains "$out" "--- task-orphan ---" "digest did not print the orphan status id"
  assert_contains "$out" "working: orphan step 6" "orphan status tail missing the newest line"
  assert_not_contains "$out" "working: orphan step 1" "orphan status tail was not bounded"
  assert_contains "$out" "$home/state/task-orphan.status" "orphan status tail did not print the full log path"

  matched_count=$(printf '%s\n' "$out" | grep -F -c 'working: surfaced once')
  orphan_count=$(printf '%s\n' "$out" | grep -F -c 'working: orphan step 6')
  [ "$matched_count" -eq 1 ] || fail "matched status log was printed $matched_count times: $out"
  [ "$orphan_count" -eq 1 ] || fail "orphan status log was printed $orphan_count times: $out"

  pass "orphan status logs are printed once with bounded tails"
}

# --- session-start secondmate recovery boundary -----------------------------


# The relaunch is the sharpest deferral: it mutates the very endpoint record the
# digest printed moments earlier. Silence would leave that stale record looking
# authoritative, so the deferred pass reports it whether or not verbose facts are
# on, and the report says the digest's records are now behind.
test_deferred_relaunch_is_always_reported() {
  local rec root home fakebin mate log spawned report
  rec=$(prepare_session_start_secondmate secondmate-relaunch-reported)
  IFS='|' read -r root home fakebin mate log spawned <<EOF
$rec
EOF

  run_session_start_secondmate "$root" "$home" "$fakebin" "$mate" "$log" "$spawned" missing >/dev/null
  wait_for_network_stage "$home" "$root" || fail "the deferred network stage never published"

  report=$(network_stage_report "$home" "$root")
  assert_contains "$report" "secondmate $SESSION_START_SECOND_MATE_ID relaunched" \
    "a relaunch performed after the digest was composed went unreported"
  assert_contains "$report" "re-read any record" \
    "the report did not tell the reader the digest's records are now behind"
  pass "session start: a deferred relaunch is always reported, so the digest's stale endpoint record cannot stand"
}

test_session_start_preserves_transiently_unreadable_tmux() {
  local rec root home fakebin mate log spawned out
  rec=$(prepare_session_start_secondmate secondmate-unreadable-pi)
  IFS='|' read -r root home fakebin mate log spawned <<EOF
$rec
EOF

  out=$(run_session_start_secondmate "$root" "$home" "$fakebin" "$mate" "$log" "$spawned" unreadable)
  wait_for_network_stage "$home" "$root" || fail "the deferred network stage never published"

  assert_contains "$(network_stage_report "$home" "$root")" \
    "SECONDMATE_LIVENESS: secondmate $SESSION_START_SECOND_MATE_ID: skipped: endpoint probe unreadable (backend=tmux)" \
    "session start did not distinguish transient unreadability from absence"
  [ ! -s "$log" ] || fail "session start touched a transiently unreadable target: $(cat "$log")"
  assert_contains "$out" "endpoint: dead (backend=tmux window=firstmate:fm-$SESSION_START_SECOND_MATE_ID)" \
    "the later cheap presence read should preserve the visible offline symptom"
  pass "session start: transient tmux unreadability never licenses a relaunch"
}

test_session_start_preserves_proven_bare_shell_recovery() {
  local rec root home fakebin mate log spawned out
  rec=$(prepare_session_start_secondmate secondmate-bare-shell)
  IFS='|' read -r root home fakebin mate log spawned <<EOF
$rec
EOF

  run_session_start_secondmate "$root" "$home" "$fakebin" "$mate" "$log" "$spawned" shell >/dev/null
  wait_for_network_stage "$home" "$root" || fail "the deferred network stage never published"

  out=$(network_stage_report "$home" "$root")
  assert_not_contains "$out" "SECONDMATE_LIVENESS:" "successful bare-shell recovery should stay non-actionable"
  assert_contains "$(cat "$log")" "kill-window -t =firstmate:=fm-$SESSION_START_SECOND_MATE_ID" \
    "the proven bare-shell path did not remove its existing dead endpoint"
  assert_contains "$(cat "$log")" "new-window" "the proven bare-shell path did not relaunch"
  pass "session start: the proven bare-shell recovery path remains intact"
}

test_session_start_relaunches_herdr_husk_secondmate() {
  local rec root home fakebin mate log state out
  rec=$(prepare_session_start_herdr_secondmate secondmate-herdr-husk)
  IFS='|' read -r root home fakebin mate log state <<EOF
$rec
EOF

  run_session_start_herdr_secondmate "$root" "$home" "$fakebin" "$mate" "$log" "$state" >/dev/null
  wait_for_network_stage "$home" "$root" || fail "the deferred network stage never published"

  out=$(network_stage_report "$home" "$root")
  assert_not_contains "$out" "SECONDMATE_LIVENESS:" "successful Herdr husk recovery should stay non-actionable"
  assert_contains "$(cat "$log")" "pane close p-old" "session start did not close the confirmed Herdr husk"
  assert_contains "$(cat "$log")" "tab create" "session start did not relaunch the Herdr secondmate"
  assert_grep 'herdr_pane_id=p-new' "$home/state/$SESSION_START_HERDR_SECOND_MATE_ID.meta" \
    "the real respawn path did not record the replacement Herdr pane"
  pass "session start: a confirmed Herdr husk is closed and relaunched"
}

# --- endpoint liveness: tmux and herdr, live and dead ------------------------

test_endpoint_liveness_tmux() {
  local rec root home fakebin out
  rec=$(new_world liveness-tmux)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  make_fake_tmux "$fakebin" "fm-sess:live-window"

  printf 'window=fm-sess:live-window\nkind=ship\n' > "$home/state/task-live.meta"
  printf 'window=fm-sess:dead-window\nkind=ship\n' > "$home/state/task-dead.meta"
  printf 'window=other-sess:live-window\nkind=ship\n' > "$home/state/task-other.meta"

  out=$(FM_FAKE_TMUX_LIST_LOG="$root/inventory" run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_contains "$out" "endpoint: alive (backend=tmux window=fm-sess:live-window)" "live tmux endpoint not reported alive"
  assert_contains "$out" "endpoint: dead (backend=tmux window=fm-sess:dead-window)" "dead tmux endpoint not reported dead"
  assert_contains "$out" "endpoint: dead (backend=tmux window=other-sess:live-window)" "reused a window in another session"
  assert_equals 1 "$(grep -Fxc 'list-windows -t =fm-sess -F #{window_name}' "$root/inventory")" \
    "startup should read one inventory for both windows in the same session"

  pass "tmux endpoint liveness shares one exact inventory per session"
}

test_endpoint_liveness_herdr() {
  local rec root home fakebin out
  rec=$(new_world liveness-herdr)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  make_fake_herdr "$fakebin" "p-live" "p-odd"

  printf 'window=sess:p-live\nkind=ship\nbackend=herdr\n' > "$home/state/task-live.meta"
  printf 'window=sess:p-dead\nkind=ship\nbackend=herdr\n' > "$home/state/task-dead.meta"
  printf 'window=sess:p-odd\nkind=ship\nbackend=herdr\n' > "$home/state/task-odd.meta"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_contains "$out" "endpoint: alive (backend=herdr window=sess:p-live)" "live herdr endpoint not reported alive"
  assert_contains "$out" "endpoint: dead (backend=herdr window=sess:p-dead)" "dead herdr endpoint not reported dead"
  assert_contains "$out" "endpoint: dead (backend=herdr window=sess:p-odd)" \
    "a probe exiting 4 for a gone surface was not reported dead"
  assert_not_contains "$out" "endpoint: error (backend=herdr window=sess:p-odd" \
    "a probe exiting 4 was mislabelled as a failed read"

  pass "herdr endpoint liveness is reported per task: alive, dead for exit 1, dead for any other probe status"
}

test_endpoint_read_death_is_isolated_and_reported() {
  local rec root home fakebin out status=0
  [ -r /proc/self/stat ] || { echo "skip: /proc not readable (the read-death shape needs process ancestry)"; return 0; }
  rec=$(new_world endpoint-death)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  make_fake_herdr_deadly_read "$fakebin" "p-live" "p-doom"

  printf 'window=sess:p-doom\nkind=ship\nbackend=herdr\n' > "$home/state/task-a-doom.meta"
  printf 'working: doomed task marker\n' > "$home/state/task-a-doom.status"
  printf 'window=sess:p-live\nkind=ship\nbackend=herdr\n' > "$home/state/task-z-live.meta"

  out=$(FM_SESSION_START_ENDPOINT_TIMEOUT=bogus run_session_start "$home" "$root" "$fakebin:$BASE_PATH") || status=$?

  expect_code 0 "$status" "one killed endpoint read must not fail the digest"
  assert_contains "$out" \
    "endpoint: error (backend=herdr window=sess:p-doom - the endpoint read died or hit its 10s bound; the digest continued past it)" \
    "a killed endpoint read was not reported as that task's own error line"
  assert_contains "$out" "endpoint: alive (backend=herdr window=sess:p-live)" \
    "the digest did not continue past the killed read to the next task"
  assert_contains "$out" "working: doomed task marker" \
    "the doomed task's status tail was lost along with its endpoint read"
  assert_contains "$out" "$(printf '\nCONTEXT\n')" \
    "a killed endpoint read cost the digest its context section"
  assert_contains "$out" "NEXT STEP" \
    "a killed endpoint read cost the digest its closing reminder"
  assert_not_contains "$out" "STARTUP TRUNCATED - SESSION START" \
    "an isolated endpoint-read death raised the truncation banner"
  assert_present "$home/state/.session-start-complete" \
    "a digest that survived a killed endpoint read did not record completion"

  pass "a killed per-task endpoint read becomes that task's error line and the digest completes"
}

test_endpoint_read_hang_is_bounded_and_reported() {
  local rec root home fakebin out status=0 stray
  rec=$(new_world endpoint-hang)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  make_fake_herdr_hanging_read "$fakebin" "p-live" "p-slow"

  printf 'window=sess:p-slow\nkind=ship\nbackend=herdr\n' > "$home/state/task-a-slow.meta"
  printf 'window=sess:p-live\nkind=ship\nbackend=herdr\n' > "$home/state/task-z-live.meta"

  # The same fake hangs the side-band home summary before the endpoint section.
  # Bound that unrelated refresh at 5s instead of paying its production 60s;
  # the endpoint's own 2s bound and descendant-cleanup assertions stay real.
  out=$(FM_HOME_SUMMARY_TIMEOUT=5 FM_SESSION_START_ENDPOINT_TIMEOUT=2 \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH") || status=$?

  expect_code 0 "$status" "a hung endpoint read must not fail the digest"
  assert_contains "$out" \
    "endpoint: error (backend=herdr window=sess:p-slow - the endpoint read died or hit its 2s bound; the digest continued past it)" \
    "a hung endpoint read was not bounded into that task's own configured bound"
  assert_contains "$out" "endpoint: alive (backend=herdr window=sess:p-live)" \
    "the digest did not continue past the hung read to the next task"
  assert_contains "$out" "$(printf '\nCONTEXT\n')" \
    "a hung endpoint read cost the digest its context section"
  assert_not_contains "$out" "STARTUP TRUNCATED - SESSION START" \
    "a bounded endpoint-read hang raised the whole-digest truncation banner"

  stray=$(pgrep -f "$fakebin/herdr" 2>/dev/null | wc -l | tr -d ' ')
  [ "$stray" -eq 0 ] || fail "the per-task read bound left $stray hung herdr process(es) behind"

  pass "a hung per-task endpoint read hits its configured bound, reports the task, and leaves nothing stuck"
}

test_endpoint_bound_rejects_padded_zero() {
  local rec root home fakebin out status=0 stray
  rec=$(new_world endpoint-padded-zero)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  make_fake_herdr_hanging_read "$fakebin" "p-live" "p-slow"

  printf 'window=sess:p-slow\nkind=ship\nbackend=herdr\n' > "$home/state/task-a-slow.meta"
  printf 'window=sess:p-live\nkind=ship\nbackend=herdr\n' > "$home/state/task-z-live.meta"

  # Only the unrelated summary gets a shorter fixture budget. The invalid
  # endpoint value must still fall back to the real 10s production bound.
  out=$(FM_HOME_SUMMARY_TIMEOUT=5 FM_SESSION_START_ENDPOINT_TIMEOUT=00 \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH") || status=$?

  expect_code 0 "$status" "a padded-zero per-read bound must not fail the digest"
  assert_contains "$out" \
    "endpoint: error (backend=herdr window=sess:p-slow - the endpoint read died or hit its 10s bound; the digest continued past it)" \
    "a padded-zero bound did not fall back to the 10s default, so the hung read went unbounded"
  assert_contains "$out" "$(printf '\nCONTEXT\n')" \
    "a padded-zero bound cost the digest its context section"

  stray=$(pgrep -f "$fakebin/herdr" 2>/dev/null | wc -l | tr -d ' ')
  [ "$stray" -eq 0 ] || fail "the fallback bound left $stray hung herdr process(es) behind"

  pass "a padded-zero per-read bound falls back to the 10s default instead of removing the bound"
}

test_perl_timeout_fallback_reports_signal_death_nonzero() {
  local toolbin cmd rc=0
  command -v perl >/dev/null 2>&1 || { echo "skip: perl not found (this case pins the perl mechanism only)"; return 0; }
  toolbin=$(mktemp -d "${TMPDIR:-/tmp}/fm-perl-timeout.XXXXXX")
  for cmd in bash perl sleep kill cat rm mktemp; do
    command -v "$cmd" >/dev/null 2>&1 && ln -s "$(command -v "$cmd")" "$toolbin/$cmd"
  done
  PATH="$toolbin" bash -c '
    . "$1/bin/fm-timeout-lib.sh"
    [ "$(fm_timeout_mechanism)" = perl ] || { echo "mechanism: $(fm_timeout_mechanism)" >&2; exit 99; }
    fm_run_timed 5 bash -c "kill -KILL \$\$"
  ' _ "$ROOT" || rc=$?
  fm_test_remove_tree "$toolbin"
  expect_code 137 "$rc" "the perl timeout fallback did not report a SIGKILLed child as 128+9"

  pass "the perl timeout fallback reports a signal death as a nonzero status"
}

test_abnormal_digest_death_banners_and_exits_zero() {
  local rec root home fakebin out status=0
  [ -r /proc/self/stat ] || { echo "skip: /proc not readable (the digest-death shape needs process ancestry)"; return 0; }
  rec=$(new_world digest-death-banner)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  # Replace the harness ps with one that TERMs the digest process itself when
  # fm-lock.sh invokes it: the shape where the digest child dies mid-stage
  # from something other than its runtime bound, which the parent used to
  # swallow silently (no banner, exit 0, rest of the digest gone).
  # ps sits below fm-lock.sh below the digest bash, so walk /proc upward.
  # Flattened cmdline matching alone is useless: timeout's bash -c inner shell
  # and the timeout wrapper carry the script path as an ARGV element, and the
  # lock stage's own command substitution leaves a subshell whose argv is
  # still `fm-session-start.sh` - only the topmost match is the digest bash
  # itself. That digest child is the topmost ancestor whose ENVIRON carries
  # FM_SESSION_START_STAGE_FILE: the parent wrapper mktemps the file and hands
  # it over with env (which never keeps it for itself), the bash -c inner
  # shell and timeout sit BELOW env, and the parent wrapper never holds it -
  # so the env marker stops the walk above the digest child and below the
  # wrapper whose death would skip the banner entirely. Kill that topmost
  # marker carrier: the digest bash whose death the parent must banner.
  mv "$fakebin/ps" "$fakebin/ps.real"
  cat > "$fakebin/ps" <<SH
#!/usr/bin/env bash
set -u
case "\$(tr '\\0' ' ' < /proc/\$PPID/cmdline 2>/dev/null)" in
  *fm-lock.sh*)
    pid=\$PPID
    target=
    matched=0
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
      [ -n "\$pid" ] && [ "\$pid" != 1 ] || break
      if tr '\\0' '\\n' < /proc/\$pid/environ 2>/dev/null | grep -q '^FM_SESSION_START_STAGE_FILE=' \
        && case "\$(tr '\\0' ' ' < /proc/\$pid/cmdline 2>/dev/null)" in *fm-session-start.sh*) true ;; *) false ;; esac; then
        target=\$pid
        matched=1
      elif [ "\$matched" -eq 1 ]; then
        break
      fi
      pid=\$(sed 's/^[^)]*) //' /proc/\$pid/stat 2>/dev/null | awk '{print \$2}')
    done
    [ -n "\$target" ] && kill -TERM "\$target" 2>/dev/null
    ;;
esac
exec "$fakebin/ps.real" "\$@"
SH
  chmod +x "$fakebin/ps"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH") || status=$?

  expect_code 0 "$status" "a digest child that died mid-stage must still let the session open (parent exits 0)"
  assert_contains "$out" \
    "STARTUP TRUNCATED - SESSION START DIED UNEXPECTEDLY (exit 143, not its runtime bound)" \
    "a digest child killed mid-stage did not name its abnormal death"
  assert_contains "$out" 'stopped during the "lock" stage' \
    "the abnormal-death banner did not name the stage that never finished"
  assert_contains "$out" \
    "wake-queue supervision-instructions read-once fleet-state network-checks context next-step" \
    "the abnormal-death banner did not list every stage that never ran"
  assert_not_contains "$out" "RUNTIME BOUND" \
    "an abnormal death was misreported as the runtime bound firing"
  assert_contains "$out" "report the exit status and the stage" \
    "the abnormal-death banner did not tell the reader to report the exit status"
  assert_not_contains "$out" "raise FM_SESSION_START_TIMEOUT" \
    "the abnormal-death banner advised raising a bound that did not fire"
  assert_not_contains "$out" "NEXT STEP" \
    "a digest that died mid-stage claimed to have reached its closing reminder"
  assert_absent "$home/state/.session-start-complete" \
    "a digest that died mid-stage recorded itself as complete"

  pass "a digest child killed mid-stage is bannered by the parent, which still exits 0"
}

# --- composition: real scripts run, not reimplemented ------------------------

test_composition_invokes_real_scripts() {
  local rec root home fakebin out
  rec=$(new_world composition)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  rm -f "$fakebin/node"

  printf 'needs-decision: pick a library\n' > "$home/state/task-z.status"
  append_wake "$home/state" signal task-z.status "needs-decision: pick a library"

  out=$(FM_FAKE_HARNESS_PID="$SESSION_START_TEST_HARNESS_PID" \
    run_session_start "$home" "$root" "$fakebin:$(fm_test_base_path_sans "$BASE_PATH" node)")

  # fm-lock.sh's own exact success text.
  assert_contains "$out" "lock acquired: harness pid" "fm-lock.sh's real output did not appear (composition, not reimplementation)"
  # fm-bootstrap.sh's own exact MISSING-tool line format.
  assert_contains "$out" "MISSING: node (install:" "fm-bootstrap.sh's real detect line did not appear verbatim"
  # fm-wake-drain.sh's real drained record (raw tab-separated queue line).
  assert_contains "$out" "$(printf 'signal\ttask-z.status\tneeds-decision: pick a library')" "fm-wake-drain.sh's real drained record did not appear"
  assert_contains "$out" "wake annotation: latest wake-EVENT observed at drain, not current state: task-z.status: needs-decision: pick a library" "fm-session-start.sh did not preserve the drain's separate annotation line"

  pass "fm-session-start.sh composes the real fm-lock.sh, fm-bootstrap.sh, and fm-wake-drain.sh output verbatim"
}

test_native_receiver_keeps_startup_wakes() {
  local rec root home fakebin state out
  rec=$(new_world native-wake-startup)
  IFS='|' read -r root home fakebin <<< "$rec"
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  state="$home/state"
  mkdir -p "$home/.claude"
  cp "$ROOT/.claude/settings.json" "$home/.claude/settings.json"
  ln -s "$(command -v jq)" "$fakebin/jq"
  append_wake "$state" check startup-fixture 'complete wake body for the native turn'
  cp "$state/.wake-queue" "$home/queue-before"

  out=$(run_named_harness_session_start claude "$home" "$root" "$fakebin:$BASE_PATH") || fail 'startup failed'
  assert_contains "$out" 'lock acquired: harness pid' 'startup did not reach the locked drain'
  assert_contains "$out" 'Queued wakes remain pending for the primary native receiver.' 'startup did not defer the queue'
  assert_not_contains "$out" 'complete wake body for the native turn' 'startup used tool output to deliver the notice'
  assert_not_contains "$out" 'WAKE_ACK_REQUIRED:' 'startup offered to acknowledge a native wake'
  cmp -s "$home/queue-before" "$state/.wake-queue" || fail 'startup changed the native queue'
  assert_absent "$state/.main-eligible-rows" 'startup granted a manual claim'
  pass 'startup leaves the whole wake for the installed native receiver'
}

# A native-owned drain prints an unchanged status appendix once per owner.
# Startup and a context re-emit have none of it in context, so both must
# still carry the full appendix after the same owner already received it.
test_startup_keeps_active_work_ahead_of_deferred_records() {
  local rec root home fakebin state path out complete i task normal_bytes full_bytes
  rec=$(new_world focused-startup)
  IFS='|' read -r root home fakebin <<< "$rec"
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  state="$home/state"
  path="$fakebin:$BASE_PATH"
  mkdir -p "$home/.claude"
  cp "$ROOT/.claude/settings.json" "$home/.claude/settings.json"
  ln -s "$(command -v jq)" "$fakebin/jq"
  for ((i=1; i<=38; i++)); do
    task="older-$i"
    printf 'kind=ship\nwindow=old:%s\nspawn_gen=old-%s\nworktree=%s/archive-%s\n' \
      "$i" "$i" "$home" "$i" > "$state/$task.meta"
    printf 'needs-decision [key=previous]: DEFERRED-RECORD-%s\n' "$i" > "$state/$task.status"
    { cat "$state/$task.meta"; printf 'park_phase=parked\n'; } > "$state/$task.parked"
  done
  printf 'needs-decision [key=review]: ACTIVE-DECISION\n' > "$state/z-review.status"
  printf 'kind=scout\nwindow=next\nspawn_gen=new\nworktree=%s/work\n' "$home" > "$state/z-review.meta"
  printf 'park_phase=stopping\n' > "$state/z-review.parked"
  printf 'spawn_gen=replaced\n' >> "$state/older-1.meta"
  mkdir -p "$state/older-2.inbox"
  : > "$state/older-2.inbox/001.msg"
  out=$(run_named_harness_session_start claude "$home" "$root" "$path") || fail 'focused startup failed'
  assert_contains "$out" 'Deferred worker records: 36' 'startup did not group committed parks'
  assert_contains "$out" 'FM_SESSION_START_FULL=1' 'startup lost the explicit inspection route'
  assert_contains "$out" 'z-review [key=review] needs-decision: ACTIVE-DECISION' 'old questions crowded out a current decision'
  assert_contains "$out" '--- older-1 ---' 'stale receipt hid a replacement'
  assert_contains "$out" '--- older-2 ---' 'committed park hid new instructions'
  assert_not_contains "$out" 'DEFERRED-RECORD-38' 'startup repeated an old record'
  complete=$(FM_SESSION_START_FULL=1 run_named_harness_session_start claude "$home" "$root" "$path" --reemit) ||
    fail 'complete inventory failed'
  assert_contains "$complete" 'DEFERRED-RECORD-38' 'full inspection lost a deferred record'
  normal_bytes=$(printf '%s' "$out" | wc -c)
  full_bytes=$(printf '%s' "$complete" | wc -c)
  [ "$((full_bytes - normal_bytes))" -ge 8000 ] || fail 'confirmed parks still dominated the digest'
  printf 'Startup digest bytes: active=%s complete=%s deferred=36\n' "$normal_bytes" "$full_bytes"
  pass 'startup groups committed parks while preserving active decisions and inspection'
}

test_native_startup_and_reemit_keep_the_full_appendix() {
  local rec root home fakebin state out path
  rec=$(new_world native-appendix-startup)
  IFS='|' read -r root home fakebin <<< "$rec"
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  state="$home/state"
  path="$fakebin:$BASE_PATH"
  mkdir -p "$home/.claude"
  cp "$ROOT/.claude/settings.json" "$home/.claude/settings.json"
  ln -s "$(command -v jq)" "$fakebin/jq"
  printf 'needs-decision [key=fmt]: choose a format\n' > "$state/task-a.status"
  append_wake "$state" check startup-fixture 'complete wake body for the native turn'

  out=$(run_named_harness_session_start claude "$home" "$root" "$path") || fail 'startup failed'
  assert_contains "$out" 'Queued wakes remain pending for the primary native receiver.' 'startup did not defer the queue'
  assert_contains "$out" 'OPEN DECISIONS (still open' 'startup omitted the open-decision appendix'
  assert_not_contains "$out" 'FLEET STATUS APPENDIX: unchanged' 'startup relied on an earlier presentation'

  # The owner's own drain after startup; it may record or reuse the memo.
  env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    FM_FAKE_HARNESS=claude FM_FAKE_HARNESS_PID="$SESSION_START_TEST_HARNESS_PID" \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$root" PATH="$path" \
    "$ROOT/bin/fm-wake-drain.sh" >/dev/null 2>&1 || fail 'the follow-up native drain failed'

  out=$(run_named_harness_session_start claude "$home" "$root" "$path" --reemit) || fail 're-emit failed'
  assert_contains "$out" 'OPEN DECISIONS (still open' 'a context re-emit lost the open-decision appendix'
  assert_contains "$out" 'choose a format' 'a context re-emit lost the open decision'
  assert_not_contains "$out" 'FLEET STATUS APPENDIX: unchanged' 'a context re-emit relied on an earlier presentation'
  assert_not_contains "$out" 'complete wake body for the native turn' 'a re-emit used tool output to deliver the notice'
  pass 'startup and a context re-emit always carry the full status appendix'
}

test_local_operation_startup_holds_only_remote_replies() {
  local rec root home fakebin state out seq generation transport tool
  rec=$(new_world mixed-local-startup)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  ln -s "$(command -v jq)" "$fakebin/jq"
  local -x PATH="$fakebin:$BASE_PATH" FM_FAKE_HARNESS_PID="$SESSION_START_TEST_HARNESS_PID"
  local -x LAVISH_AXI_STATE_DIR="$TMP_ROOT/mixed-startup-lavish"
  mkdir -p "$LAVISH_AXI_STATE_DIR"
  printf '%s\n' '{"sessions":[]}' > "$LAVISH_AXI_STATE_DIR/state.json"
  state="$home/state"
  transport="$home/transport.log"
  for tool in ssh scp rsync curl wget; do
    cat > "$fakebin/$tool" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${0##*/}" >> "$FM_TEST_TRANSPORT_LOG"
exit 91
SH
    chmod +x "$fakebin/$tool"
  done
  : > "$home/config/local-operation"
  append_wake "$state" check fixture-local 'local notice for this turn'
  append_wake "$state" check procevent:remote-reply-fixture:10 'deferred remote notice'
  tail -n 1 "$state/.wake-queue" > "$home/deferred-row"
  seq=$(awk -F '\t' '$4 == "fixture-local" {print $2}' "$state/.wake-queue")

  # Local operation defers fleet traffic only: the startup drain presents the
  # local row at once and leaves the remote reply queued, with no scoped review.
  out=$(FM_TEST_TRANSPORT_LOG="$transport" run_session_start "$home" "$root" "$fakebin:$BASE_PATH") ||
    fail 'session start failed'
  printf '%s\n' "$out" > "$home/startup.out"
  assert_contains "$out" 'lock acquired: harness pid' 'the fixture did not hold the startup lock'
  assert_contains "$out" 'local notice for this turn' 'startup withheld the local row'
  assert_not_contains "$out" 'deferred remote notice' 'startup presented the remote reply during local operation'
  assert_not_contains "$out" 'WAKE QUEUE DEFERRED' 'startup still required scoped review'
  generation=$(fm_test_wake_generation "$home/startup.out")
  [ -n "$generation" ] || fail 'startup offered no acknowledgement for the local row'
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-wake-drain.sh" \
    --ack "$seq" --recovery-generation "$generation" >/dev/null || fail 'could not acknowledge the local row'
  cmp -s "$home/deferred-row" "$state/.wake-queue" || fail 'the acknowledgement changed the remote reply'

  rm -f -- "$home/config/local-operation"
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-wake-drain.sh" 2>&1) ||
    fail 'the drain after local operation failed'
  assert_contains "$out" 'deferred remote notice' 'the remote reply stayed held after local operation ended'
  [ ! -s "$transport" ] || fail 'startup attempted outbound transport'
  pass 'local operation presents local rows at startup and holds only remote replies until it ends'
}

test_locked_startup_surfaces_open_primary_actions() {
  local rec root home fakebin state out seq fingerprint generation
  local key='primary-action:pending-install:verify-work'
  local deferred_key='primary-action:saved-install:resume-check' lane work
  rec=$(new_world pending-primary-actions)
  IFS='|' read -r root home fakebin <<< "$rec"
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  ln -s "$(command -v jq)" "$fakebin/jq"
  state="$home/state"
  local -x FM_HOME="$home" FM_STATE_OVERRIDE="$state"
  : > "$home/config/local-operation"
  printf '%s\n' 'saved-install Verify the installed tree before continuing' > "$home/saved-handoff"
  printf '123\nGeneral pause\npending-install\n' > "$state/.pause-general"
  cp "$state/.pause-general" "$home/pause-before"
  printf '18721\n' > "$state/.wake-queue.seq"
  append_wake "$state" check procevent:remote-reply-fixture:deferred 'deferred remote reply'
  cp "$state/.wake-queue" "$home/deferred-before"
  bash "$ROOT/bin/fm-primary-action.sh" open pending-install verify-work 'Verify first work for the local installation' --require-check ||
    fail 'could not open the eligible continuation action'
  bash "$ROOT/bin/fm-primary-action.sh" open held-install keep-pin 'Wait for the reviewed pin and host admission' --require-check ||
    fail 'could not open the held continuation action'
  seq=$(awk -F '\t' -v key="$key" '$4 == key {print $2}' "$state/.wake-queue")
  fingerprint=$(bash "$ROOT/bin/fm-wake-drain.sh" --fingerprint-row "$seq" check "$key") ||
    fail 'could not fingerprint the continuation check'
  bash "$ROOT/bin/fm-wake-drain.sh" --select "$seq" check "$key" --fingerprint "$fingerprint" \
    > "$home/selected" 2> "$home/selected.err" || fail 'could not present the continuation check'
  generation=$(fm_test_wake_generation "$home/selected.err")
  [ -n "$generation" ] || fail 'continuation selection had no recovery generation'
  bash "$ROOT/bin/fm-wake-drain.sh" --ack "$seq" --recovery-generation "$generation" --fingerprint "$fingerprint" ||
    fail 'could not acknowledge the continuation check'
  ! grep -Fq "$key" "$state/.wake-queue" || fail 'the check remained queued'
  cp "$state/.wake-queue" "$home/queue-before"

  out=$(run_codex_session_start "$home" "$root" "$fakebin:$BASE_PATH") || fail 'successor startup failed'
  local -x PATH="$fakebin:$BASE_PATH" FM_FAKE_HARNESS=codex
  local -x FM_FAKE_HARNESS_PID="$SESSION_START_TEST_HARNESS_PID"
  assert_contains "$out" 'lock acquired: harness pid' 'startup never obtained the authority to act'
  assert_contains "$out" 'OPEN PRIMARY ACTIONS' 'startup omitted the open primary work'
  assert_contains "$out" 'resume eligible work from the open actions or the saved handoff in this first turn' \
    'startup did not carry the first-turn continuation rule into the handoff'
  assert_contains "$out" "$(
    printf 'eligible\ttask=pending-install\tkey=verify-work\towner=primary\tVerify first work'
  )" 'the acknowledged check hid work that still needed proof'
  assert_contains "$out" "$(printf 'held\ttask=held-install\tkey=keep-pin\towner=primary')" \
    'startup did not preserve the held lane and its owner'
  assert_not_contains "$out" 'deferred remote reply' 'startup disclosed the deferred row'
  assert_not_contains "$out" 'WAKE_ACK_REQUIRED:' 'startup offered to acknowledge the unselected queue'
  [ -f "$state/primary-actions/pending-install/verify-work" ] &&
    [ -f "$state/primary-actions/held-install/keep-pin" ] || fail 'startup closed a pending lane'
  cmp -s "$home/queue-before" "$state/.wake-queue" || fail 'startup modified the mixed queue'
  awk -F '\t' '$2 == 18722' "$state/.wake-queue" | cmp -s "$home/deferred-before" - || fail 'startup changed 18722'
  cmp -s "$home/pause-before" "$state/.pause-general" || fail 'startup changed the general pause'

  # The successor reads an additional lane from the saved handoff in this
  # turn. It has no order or action yet, and the pause covers that lane.
  read -r lane work < "$home/saved-handoff" || fail 'no remaining work in the handoff'
  [ ! -e "$state/primary-actions/$lane" ] && [ ! -e "$state/$lane.inbox" ] ||
    fail 'fixture created the handoff lane before the successor could decide'
  if FM_TASK_ID=pending-install bash "$ROOT/bin/fm-primary-action.sh" defer-paused "$lane" resume-check "$work"; then
    fail 'a worker recorded the primary continuation'
  fi
  bash "$ROOT/bin/fm-primary-action.sh" defer-paused "$lane" resume-check "$work" ||
    fail 'the successor could not turn its saved work into a checked blocker'
  assert_contains "$out" 'fm-primary-action.sh defer-paused TASK KEY DETAILS' 'startup omitted the native blocker entry'
  assert_contains "$(cat "$state/primary-actions/$lane/resume-check")" \
    "Blocked by task pause. Owner: primary. Trigger: task pause clears. $work" 'the blocker lost its owner or trigger'
  [ ! -e "$state/$lane.inbox" ] || fail 'the blocked lane received an order'
  seq=$(awk -F '\t' -v key="$deferred_key" '$4 == key {print $2}' "$state/.wake-queue")
  case "$seq" in ''|*[!0-9]*) fail 'the saved work did not produce exactly one checked row' ;; esac
  awk -F '\t' -v seq="$seq" '$2 == seq' "$state/.wake-queue" > "$home/saved-row"
  cp "$state/.wake-queue" "$home/blocked-queue"
  if out=$(bash "$ROOT/bin/fm-wake-drain.sh" --fingerprint-row "$seq" check "$deferred_key" 2>&1); then
    fail 'the native selector admitted the held continuation'
  fi
  assert_contains "$out" 'paused or retired' 'the selector did not identify the active pause'
  cmp -s "$home/pause-before" "$state/.pause-general" || fail 'registering the blocker changed the pause'
  cmp -s "$home/blocked-queue" "$state/.wake-queue" || fail 'the refusal changed the queue'

  # An explicit admission for only this fixture lane clears the exact guard.
  bash "$ROOT/bin/fm-pause-general.sh" --home-only on --also "$lane" || fail 'the local admission could not clear the lane pause'
  { cat "$home/pause-before"; printf '%s\n' "$lane"; } | cmp -s "$state/.pause-general" - ||
    fail 'the admission changed the general pause or another exemption'
  cmp -s "$home/blocked-queue" "$state/.wake-queue" || fail 'the new admission republished a wake'
  bash "$ROOT/bin/fm-primary-action.sh" defer-paused "$lane" resume-check "$work" ||
    fail 'the successor could not reconcile the exact blocker after its condition cleared'
  cmp -s "$home/blocked-queue" "$state/.wake-queue" || fail 'the retry duplicated the wake'
  fingerprint=$(bash "$ROOT/bin/fm-wake-drain.sh" --fingerprint-row "$seq" check "$deferred_key") ||
    fail 'the original row stayed unavailable after the lane was admitted'
  bash "$ROOT/bin/fm-wake-drain.sh" --select "$seq" check "$deferred_key" --fingerprint "$fingerprint" \
    > "$home/resumed" 2> "$home/resumed.err" || fail 'the cleared trigger could not be presented'
  [ "$(fm_test_single_wake_sequence "$home/resumed")" = "$seq" ] ||
    fail 'the selector presented a different row or more than one row'
  awk -F '\t' -v seq="$seq" '$2 == seq' "$home/resumed" | cmp -s "$home/saved-row" - ||
    fail 'the resumed event was not the original scoped row'
  generation=$(fm_test_wake_generation "$home/resumed.err")
  [ -n "$generation" ] || fail 'resumed trigger had no recovery generation'
  bash "$ROOT/bin/fm-wake-drain.sh" --ack "$seq" --recovery-generation "$generation" --fingerprint "$fingerprint" ||
    fail 'could not acknowledge the resumed trigger'
  cmp -s "$home/queue-before" "$state/.wake-queue" || fail 'the resumed action changed another row'
  [ -f "$state/primary-actions/$lane/resume-check" ] && [ ! -e "$state/$lane.inbox" ] ||
    fail 'presenting the restored trigger closed the obligation or invented a worker order'
  pass 'the successor registers saved work as a checked blocker, and only the original row becomes presentable after its pause clears'
}

test_defer_paused_retries_interrupted_publication() {
  local rec root home fakebin state folder pending wake_key seq fingerprint generation
  local work='Verify the original installation after admission'
  rec=$(new_world paused-publication-retry)
  IFS='|' read -r root home fakebin <<< "$rec"
  make_fake_ps_harness "$fakebin" codex
  state="$home/state"
  local -x FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_STATE_OVERRIDE="$state"
  local -x PATH="$fakebin:$BASE_PATH" FM_FAKE_HARNESS=codex
  local -x FM_FAKE_HARNESS_PID="$SESSION_START_TEST_HARNESS_PID"
  : > "$home/config/local-operation"
  printf '123\nGeneral pause\n' > "$state/.pause-general"
  printf '18721\n' > "$state/.wake-queue.seq"
  append_wake "$state" check procevent:remote-reply-fixture:deferred 'deferred remote reply'
  bash "$ROOT/bin/fm-lock.sh" || fail 'the simulated successor could not acquire the native lock'
  bash "$ROOT/bin/fm-primary-action.sh" open held-install keep-pin 'Wait for the other lane' --require-check ||
    fail 'could not seed the other held lane'

  # Keep the mixed queue bytes apart while a directory at its path refuses
  # the append. The native writer must have staged its own intent first.
  mv -- "$state/.wake-queue" "$home/queue-before"
  mkdir "$state/.wake-queue"
  if bash "$ROOT/bin/fm-primary-action.sh" defer-paused pending-install retry-check "$work" > "$home/failure" 2>&1; then
    fail 'the blocked append appeared successful'
  fi
  rmdir "$state/.wake-queue"
  cp "$home/queue-before" "$state/.wake-queue"
  folder="$state/primary-actions/pending-install"
  pending="$folder/.check-pending-retry-check"
  [ -s "$pending" ] || fail 'the interrupted writer did not save its intent'
  cmp -s "$pending" "$folder/retry-check" || fail 'the interrupted writer changed the description'
  [ ! -e "$folder/.check-published-retry-check" ] || fail 'the blocked append was recorded as published'
  cp "$pending" "$home/description-before"

  bash "$ROOT/bin/fm-pause-general.sh" --home-only on --also pending-install ||
    fail 'the fixture could not clear only the pending lane'
  printf '123\nGeneral pause\npending-install\n' | cmp -s "$state/.pause-general" - ||
    fail 'the admission affected other lanes'
  if bash "$ROOT/bin/fm-primary-action.sh" defer-paused pending-install new-check "$work"; then
    fail 'a fresh deferral was accepted without a pause'
  fi
  if bash "$ROOT/bin/fm-primary-action.sh" defer-paused pending-install retry-check 'Different work'; then
    fail 'the retry replaced the saved description'
  fi
  cmp -s "$home/description-before" "$pending" || fail 'a rejected retry changed the saved intent'
  cmp -s "$home/queue-before" "$state/.wake-queue" || fail 'a rejected deferral touched the queue'
  bash "$ROOT/bin/fm-primary-action.sh" defer-paused pending-install retry-check "$work" ||
    fail 'the original intent could not be published after its pause cleared'
  cmp -s "$home/description-before" "$folder/.check-published-retry-check" ||
    fail 'the published proof differs from the intended description'
  [ ! -e "$pending" ] || fail 'the published intent stayed pending'
  wake_key='primary-action:pending-install:retry-check'
  seq=$(awk -F '\t' -v key="$wake_key" '$4 == key {print $2}' "$state/.wake-queue")
  case "$seq" in ''|*[!0-9]*) fail 'retry did not publish exactly one row' ;; esac
  fingerprint=$(bash "$ROOT/bin/fm-wake-drain.sh" --fingerprint-row "$seq" check "$wake_key") ||
    fail 'the recovered row was not presentable'
  bash "$ROOT/bin/fm-wake-drain.sh" --select "$seq" check "$wake_key" --fingerprint "$fingerprint" \
    > "$home/selected" 2> "$home/selected.err" || fail 'the recovered row could not be selected'
  [ "$(fm_test_single_wake_sequence "$home/selected")" = "$seq" ] || fail 'selection included another row'
  generation=$(fm_test_wake_generation "$home/selected.err")
  [ -n "$generation" ] || fail 'the recovered row had no recovery generation'
  bash "$ROOT/bin/fm-wake-drain.sh" --ack "$seq" --recovery-generation "$generation" --fingerprint "$fingerprint" ||
    fail 'the recovered row could not be acknowledged'
  bash "$ROOT/bin/fm-primary-action.sh" defer-paused pending-install retry-check "$work" ||
    fail 'the acknowledged publication could not be reconciled'
  cmp -s "$home/queue-before" "$state/.wake-queue" || fail 'a retry touched 18722, the other held row, or duplicated the check'
  cmp -s "$home/description-before" "$folder/retry-check" || fail 'the obligation did not survive acknowledgement'
  pass 'a paused intent interrupted before append can publish once after its pause clears'
}

test_session_start_seeds_the_outcome_display_tail_while_away() {
  local rec root home fakebin out store tail
  rec=$(new_world outcome-tail-seed)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  ln -s "$(command -v jq)" "$fakebin/jq"
  store="$home/state/branch-outcomes.jsonl"
  tail="$home/state/.branch-outcomes-tail.jsonl"
  FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" append \
    --task task-a --verdict captain --summary 'decision still waiting' >/dev/null \
    || fail "could not store the captain outcome"
  FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" mark-read --through 1 || fail "could not mark the outcome read"
  rm -f "$tail"
  FM_HOME="$home" "$ROOT/bin/fm-afk-contract.sh" enter --words 'away for the afternoon' >/dev/null \
    || fail "could not record the away posture"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_contains "$out" "away posture recorded" "the digest did not report the away posture"
  assert_contains "$out" "lock acquired:" "the fixture did not hold the fleet lock needed to seed the tail"
  [ -f "$tail" ] || fail "session start did not seed the display tail copy of an existing outcome store while away"
  [ "$(cat "$tail")" = "$(cat "$store")" ] || fail "the seeded display tail is not the store's rows verbatim"
  [ "$(cat "$home/state/.branch-outcomes-cursor")" = 1 ] || fail "seeding the display tail moved the read cursor"
  [ ! -e "$home/state/.branch-outcomes-processed" ] || fail "seeding the display tail acknowledged the captain outcome"
  pass "session start seeds an existing outcome store's absent display tail copy while away, moving no marker"
}

# --- deferred network stage -------------------------------------------------

install_gated_gh() {
  local fakebin=$1 release_marker=$2 finished_marker=$3
  cat > "$fakebin/gh" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = auth ]; then
  while [ ! -e '$release_marker' ]; do sleep 0.1; done
  : > '$finished_marker'
  exit 1
fi
exit 0
SH
  chmod +x "$fakebin/gh"
}

make_github_project_with_local_fetch() {
  local home=$1
  local project="$home/projects/github" origin="$home/github-origin.git"
  fm_git_init_commit "$project"
  fm_git_add_origin "$project" "$origin"
  git -C "$project" remote set-url --push origin https://github.com/example/project.git
}

# The locked startup scan may need the same expensive current-state read that a
# busy validation makes slow. It belongs to the detached startup worker, so the
# digest must finish while that read is still outstanding. A separate case
# releases the read immediately and verifies the durable inactive-outcome wake.
# The held read makes the nonblocking assertion independent of a fixed sleep.
test_inactive_reconcile_case() {
  local mode=$1 rec root home fakebin world worktree crew_state calls out waited=0
  local release_gate read_finished
  rec=$(new_world inactive-reconcile-deferred)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  world=${root%/root}
  worktree="$world/child-worktree"
  crew_state="$world/slow-crew-state.sh"
  calls="$world/no-mistakes-state.calls"
  ln -s "$ROOT/bin" "$root/bin"
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  fm_git_init_commit "$worktree"

  release_gate="$world/slow-state-read.release"
  read_finished="$world/slow-state-read.finished"
  [ "$mode" != wake ] || : > "$release_gate"
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
set -u
if [ "${1:-}" = --version ]; then
  printf '%s\n' 'no-mistakes version v1.46.0 (fake) 2026-06-27T00:02:18Z'
  exit 0
fi
if [ "${1:-} ${2:-}" = 'axi status' ]; then
  if [ "${FM_BOOTSTRAP_NETWORK:-}" = only ]; then
    printf '%s\n' 'deferred' >> "${FM_FAKE_NM_CALLS:?}"
  else
    printf '%s\n' 'blocking' >> "${FM_FAKE_NM_CALLS:?}"
  fi
  # Stay outstanding until the case releases this read. A caller that waits for
  # it therefore waits indefinitely rather than for a fixed interval a loaded
  # host could out-run. The tick bound only stops a broken case hanging forever.
  ticks=0
  while [ ! -e "${FM_FAKE_NM_RELEASE:?}" ] && [ "$ticks" -lt 300 ]; do
    sleep 0.1
    ticks=$((ticks + 1))
  done
  : > "${FM_FAKE_NM_READ_FINISHED:?}"
  printf '%s\n' 'slow validation state answered'
fi
exit 0
SH
  cat > "$crew_state" <<'SH'
#!/usr/bin/env bash
set -u
no-mistakes axi status >/dev/null
printf '%s\n' 'state: done · source: run-step · passed'
SH
  chmod +x "$fakebin/no-mistakes" "$crew_state"

  fm_write_meta "$home/state/slow-child.meta" \
    'window=firstmate:fm-slow-child' "worktree=$worktree" 'project=firstmate' \
    'harness=codex' 'kind=scout' 'mode=no-mistakes' 'yolo=off' 'spawn_gen=slow-child.1'
  printf '%s\n' 'working: validating' > "$home/state/slow-child.status"
  : > "$home/state/slow-child.turn-ended"
  touch -t 202001010000 "$home/state/slow-child.meta" \
    "$home/state/slow-child.status" "$home/state/slow-child.turn-ended"

  out=$(FM_BACKEND=tmux FM_FAKE_HARNESS_PID="$SESSION_START_TEST_HARNESS_PID" \
    FM_FAKE_NM_CALLS="$calls" FM_FAKE_NM_RELEASE="$release_gate" \
    FM_FAKE_NM_READ_FINISHED="$read_finished" FM_INACTIVE_RECONCILE_SECS=60 \
    FM_INACTIVE_RECONCILE_BUDGET_SECS=30 FM_INACTIVE_CREW_STATE_BIN="$crew_state" \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "SESSION START" "the digest did not complete"
  if [ "$mode" = held ]; then
    while ! grep -q '^deferred$' "$calls" 2>/dev/null && [ "$waited" -lt 450 ]; do
      sleep 0.1
      waited=$((waited + 1))
    done
    grep -Fxq 'deferred' "$calls" || fail \
      "the deferred state read never started after $waited polls (calls=$(cat "$calls" 2>/dev/null), stage=$(tr '\n' ';' < "$home/state/.startup-network.status" 2>/dev/null), acquire_lock=$(cat "$home/state/.lock.acquire/pid" 2>/dev/null), report=$(network_stage_report "$home" "$root" 2>/dev/null))"
    assert_absent "$read_finished" \
      "the digest waited for inactive reconciliation's still-unreleased state read"
    if grep -q '^blocking$' "$calls" 2>/dev/null; then
      fail "the digest called the slow state reader on its blocking path"
    fi
    : > "$release_gate"
    pass "session start: inactive reconciliation does not block the digest"
    return
  fi

  while ! grep -Fq $'\tcheck\tinactive-outcome:' "$home/state/.wake-queue" 2>/dev/null \
    && [ "$waited" -lt 450 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  assert_grep 'check	inactive-outcome:' "$home/state/.wake-queue" \
    "the deferred scan's terminal finding never reached the durable wake queue (calls=$(cat "$calls" 2>/dev/null), report=$(network_stage_report "$home" "$root" 2>/dev/null), queue=$(cat "$home/state/.wake-queue" 2>/dev/null))"
  [ "$(grep -c '^deferred$' "$calls" 2>/dev/null || true)" -eq 1 ] \
    || fail "the deferred scan did not make exactly one slow state read"
  pass "session start: inactive reconciliation retains its durable wake"
}
test_inactive_reconcile_never_blocks_the_digest() { test_inactive_reconcile_case held; }
test_inactive_reconcile_delivers_wake() { test_inactive_reconcile_case wake; }

# The headline guarantee: an unreachable host delays a reported CHECK, never the
# startup. A gate holds the fake host until the digest returns, so host load does
# not affect the assertion; the digest must say so and the sweeps must land after.
test_unreachable_network_never_blocks_the_digest() {
  local rec root home fakebin network_finished network_release out started elapsed
  rec=$(new_world slow-network)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  ln -s "$ROOT/bin" "$root/bin"
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  make_github_project_with_local_fetch "$home"
  network_finished="${root%/root}/network-finished"
  network_release="${root%/root}/network-release"
  install_gated_gh "$fakebin" "$network_release" "$network_finished"

  started=$(date +%s)
  out=$(TMUX='' FM_STARTUP_NETWORK_TIMEOUT=360 FM_FAKE_PS_SHELL_PROCESS=1 FM_FAKE_HARNESS_PID=$$ \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  elapsed=$(( $(date +%s) - started ))

  network_was_running=yes
  [ ! -e "$network_finished" ] || network_was_running=no
  : > "$network_release"
  [ "${network_was_running:-no}" = yes ] \
    || fail "the deferred network check finished before the digest returned (${elapsed}s)"
  assert_contains "$out" "SESSION START" "the digest did not complete"
  assert_contains "$out" "IN PROGRESS - the deferred network checks have not finished yet." \
    "the digest did not disclose that its network checks were still running"
  assert_contains "$out" "NOT yet confirmed: GitHub authentication" \
    "the digest did not name the checks it has not confirmed"
  assert_not_contains "$out" "NEEDS_GH_AUTH" \
    "the digest reported a GitHub-auth verdict it could not yet have"

  # ... and the work itself still happens, off the blocking path.
  # Wait on the published stage state; 300s is only a safety cap for a loaded host.
  wait_for_network_stage "$home" "$root" 300 \
    || fail "the deferred stage never finished: $(network_stage_report "$home" "$root")"
  assert_contains "$(network_stage_report "$home" "$root")" "NEEDS_GH_AUTH" \
    "the deferred stage lost the GitHub-auth verdict it was deferring"
  pass "session start: an unreachable host delays a reported check, not the digest"
}

# A result the digest could not print must still reach the agent by itself. The
# opposite half of the handshake - a printed result never ALSO queuing a wake -
# is asserted deterministically in tests/fm-startup-network.test.sh, where the
# claim can be set up directly instead of raced against digest composition.
test_deferred_result_reaches_the_agent_when_the_digest_cannot_print_it() {
  local rec root home fakebin queue out network_release network_finished
  rec=$(new_world network-wake)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  ln -s "$ROOT/bin" "$root/bin"
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  make_github_project_with_local_fetch "$home"
  network_release="${root%/root}/network-release"
  network_finished="${root%/root}/network-finished"
  install_gated_gh "$fakebin" "$network_release" "$network_finished"
  queue="$home/state/.wake-queue"

  out=$(TMUX='' FM_STARTUP_NETWORK_TIMEOUT=360 FM_FAKE_PS_SHELL_PROCESS=1 FM_FAKE_HARNESS_PID=$$ \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_contains "$out" "IN PROGRESS - the deferred network checks have not finished yet." \
    "the digest did not say that the deferred result was still outstanding"
  assert_not_contains "$out" "NEEDS_GH_AUTH" \
    "the digest printed a GitHub-auth result before the gated read was released"
  : > "$network_release"
  wait_for_network_stage "$home" "$root" 300 || fail "the deferred stage never finished"
  wait_for_network_wake "$home" 300 || fail "the deferred stage never settled wake delivery"
  assert_present "$network_finished" "the gated network probe never finished"
  assert_contains "$(network_stage_report "$home" "$root")" "NEEDS_GH_AUTH" \
    "the deferred stage lost the GitHub-auth verdict it was deferring"
  assert_grep 'check	startup-network' "$queue" \
    "a result the digest could not print never reached the agent: $(cat "$queue" 2>/dev/null)"
  pass "session start: a deferred result the digest outran still reaches the agent as a wake"
}

# A read-only session has no lock, so it neither owns the mutating sweeps nor has
# any action a GitHub-auth verdict would gate. It must say that plainly instead of
# quietly dropping the checks.
test_read_only_session_declares_skipped_network_checks() {
  local rec root home fakebin out
  rec=$(new_world network-read-only)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  printf '999999\n' > "$home/state/.lock"
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
case "$*" in
  *"-p 999999"*) printf 'claude\n'; exit 0 ;;
  *"comm="*|*"args="*) printf 'bash\n'; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/ps"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "READ-ONLY SESSION" "the read-only fixture did not actually refuse the lock"
  assert_contains "$out" "skipped (read-only session) - GitHub authentication" \
    "a read-only session did not declare its skipped network checks"
  assert_absent "$home/state/.startup-network.status" \
    "a read-only session started the deferred stage it has no authority for"
  pass "session start: a read-only session declares its skipped network checks rather than dropping them"
}

# The compatibility verdict costs three tasks-axi subprocesses and one session
# start needs it twice. The digest must pay for it once.
test_tasks_axi_compatibility_is_probed_once() {
  local rec root home fakebin log probes
  rec=$(new_world tasks-axi-once)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  make_fake_tasks_axi_compact "$fakebin"
  log="$home/tasks-axi.log"
  printf '# Backlog\n\n## In flight\n\n## Queued\n' > "$home/data/backlog.md"

  FM_FAKE_TASKS_AXI_LOG="$log" run_session_start "$home" "$root" "$fakebin:$BASE_PATH" >/dev/null

  probes=$(grep -Fxc 'mode=none --version' "$log" || true)
  [ "$probes" -eq 1 ] \
    || fail "the synchronous session-start flow version-probed tasks-axi $probes times: $(cat "$log")"
  probes=$(grep -Fxc 'mode=none update --help' "$log" || true)
  [ "$probes" -eq 1 ] \
    || fail "the synchronous session-start flow probed update --help $probes times: $(cat "$log")"
  for probe in '--version' 'update --help' 'mv --help'; do
    if grep -Fqx "mode=skip $probe" "$log"; then
      fail "bootstrap repeated the cached tasks-axi compatibility probe: $(cat "$log")"
    fi
  done
  assert_grep 'ready --file' "$log" "the backlog listing never ran, so the verdict was not actually reused"
  pass "session start: its compatibility verdict is reused by bootstrap; deferred checks probe independently"
}

# --- fleet-state digest: compact backlog rendering --------------------------

# A backlog whose Done section, held row, blocked row, and plain queued rows can
# each be told apart in the rendered digest. DONE-ROW-LINE and the *-BODY-LINE
# markers exist so a leak is unmistakable.
write_long_body_backlog() {
  local path=$1 i=1
  cat > "$path" <<'EOF'
# Backlog

## In flight
- [ ] compact-startup - Compact startup digest (repo: firstmate) (kind: ship) (since 2026-07-15) (hold: captain choice pending) (hold-kind: captain)
  OVERSIZED-BODY-LINE current startup leaks task note bodies into the session digest.
  Another long body line that should not be printed after the fix.

## Queued
- [ ] blocked-followup - Follow compact startup blocked-by: compact-startup - waits for implementation (repo: firstmate) (kind: scout) (since 2026-07-15)
  QUEUED-BODY-LINE this is another long multiline note.
- [ ] held-queued - Held queued work (repo: firstmate) (kind: ship) (hold: captain choice pending) (hold-kind: captain)
EOF
  while [ "$i" -le 25 ]; do
    printf -- '- [ ] plain-%s - Plain queued item %s (repo: firstmate) (kind: ship)\n' "$i" "$i" >> "$path"
    i=$((i + 1))
  done
  cat >> "$path" <<'EOF'

## Done
- [x] landed-earlier - DONE-ROW-LINE already landed and torn down (repo: firstmate) (kind: ship)
EOF
}

test_backlog_compact_tasks_axi_omits_bodies_and_keeps_metadata() {
  local rec root home fakebin out log
  rec=$(new_world backlog-compact-tasks-axi)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_tasks_axi_compact "$fakebin"
  make_fake_ps_claude "$fakebin"
  write_long_body_backlog "$home/data/backlog.md"
  mkdir -p "$home/projects/firstmate"
  printf 'window=fm-sess:compact\nworktree=%s\nproject=firstmate\nkind=ship\n' "$home/projects/firstmate" \
    > "$home/state/compact-startup.meta"
  log="$home/tasks-axi.log"

  out=$(FM_FAKE_TASKS_AXI_LOG="$log" FM_FAKE_TASKS_AXI_READY=3 \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "compact backlog listing (tasks-axi; done rows omitted; every in-flight, held, and blocked row shown in full; ready queued bounded to 20; task bodies omitted)" \
    "compatible tasks-axi backend did not render the compact backlog listing"
  assert_contains "$out" "tasks[1]{id,state,kind,repo,title,blocked_by,hold_kind,hold_reason}:" \
    "tasks-axi compact listing omitted the expected structured field header"
  assert_contains "$out" "compact-startup,in_flight,ship,firstmate,Compact startup digest,none,captain,captain choice pending" \
    "tasks-axi compact listing omitted in-flight identity, state, or hold metadata"
  assert_contains "$out" "held-queued,queued,ship,firstmate,Held queued work,none,captain,captain choice pending" \
    "tasks-axi compact listing omitted a held row or its hold metadata"
  assert_contains "$out" 'blocked-followup,queued,scout,firstmate,Follow compact startup,compact-startup,"-","-"' \
    "tasks-axi compact listing omitted blocked-by metadata"
  assert_contains "$out" "ready-3,queued,ship,firstmate,Ready item 3" \
    "tasks-axi compact listing omitted a dispatchable queued row inside the bound"
  assert_not_contains "$out" "OVERSIZED-BODY-LINE" "tasks-axi compact digest leaked an in-flight task body"
  assert_not_contains "$out" "QUEUED-BODY-LINE" "tasks-axi compact digest leaked a queued task body"
  assert_not_contains "$out" "DONE-ROW-LINE" "tasks-axi compact digest listed a done row at startup"
  assert_contains "$out" "--- compact-startup ---" "in-flight meta identity disappeared from startup recovery digest"
  assert_contains "$out" "worktree=$home/projects/firstmate" "in-flight recovery worktree identity disappeared from startup digest"
  assert_contains "$out" "Full task bodies remain available on demand: bin/fm-tasks-axi.sh show <id> --full" \
    "compact digest omitted the full-body lookup pointer"
  assert_contains "$out" "ready_public_followups: 0 delivery-ready obligations" \
    "the composed listing dropped a real signal from the dispatchable set"
  # One section pointer, not one repeated help block per composed group.
  assert_not_contains "$out" "help[1]:" \
    "the composed listing repeated tasks-axi's per-group help block"

  # The fake refuses a body field, an unfiltered listing, and a done listing, so
  # a clean render already proves those were never asked for; pin the group
  # filters the listing is built from.
  assert_grep "--state in_flight --fields blocked_by,hold_kind,hold_reason" "$log" \
    "session start did not ask tasks-axi for the in-flight group"
  assert_grep "--state held --fields blocked_by,hold_kind,hold_reason" "$log" \
    "session start did not ask tasks-axi for the held group"
  assert_grep "--state queued --blocked --fields blocked_by,hold_kind,hold_reason" "$log" \
    "session start did not ask tasks-axi for the blocked queued group"
  assert_grep "ready --file $home/data/backlog.md" "$log" \
    "session start did not ask tasks-axi for the dispatchable queued set"

  pass "compatible tasks-axi backlog rendering drops done rows and keeps every in-flight, held, and blocked row"
}

# The bound may only ever cut the dispatchable-now listing, and whatever it cuts
# must be disclosed with an exact count and the command that shows the rest.
test_backlog_queued_bound_discloses_its_remainder() {
  local rec root home fakebin out
  rec=$(new_world backlog-queued-bound)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_tasks_axi_compact "$fakebin"
  make_fake_ps_claude "$fakebin"
  write_long_body_backlog "$home/data/backlog.md"

  out=$(FM_FAKE_TASKS_AXI_READY=7 FM_SESSION_START_QUEUED_LIMIT=3 \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "ready-3,queued,ship,firstmate,Ready item 3" \
    "the queued bound dropped a row inside its own limit"
  assert_not_contains "$out" "ready-4,queued" "the queued bound did not actually bound the ready listing"
  assert_contains "$out" "(shown 3 of 7 ready queued item(s))" \
    "the bounded queued listing did not report what it showed"
  assert_contains "$out" "(4 more queued - bin/fm-tasks-axi.sh ready)" \
    "the bounded queued listing did not disclose an exact remainder and how to see it"

  # The bound is for dispatchable work only: held and blocked rows stay whole.
  assert_contains "$out" "held-queued,queued,ship,firstmate,Held queued work,none,captain,captain choice pending" \
    "the queued bound swallowed a held row"
  assert_contains "$out" 'blocked-followup,queued,scout,firstmate,Follow compact startup,compact-startup,"-","-"' \
    "the queued bound swallowed a blocked row"
  assert_contains "$out" "compact-startup,in_flight,ship,firstmate,Compact startup digest,none,captain,captain choice pending" \
    "the queued bound swallowed an in-flight row"

  pass "the startup backlog bound cuts only dispatchable queued rows and discloses the remainder exactly"
}

test_backlog_compact_manual_backend_skips_indented_bodies() {
  local rec root home fakebin out
  rec=$(new_world backlog-compact-manual)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  printf '%s\n' manual > "$home/config/backlog-backend"
  write_long_body_backlog "$home/data/backlog.md"

  out=$(FM_SESSION_START_QUEUED_LIMIT=4 run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "compact backlog listing (manual backend; done rows omitted; every in-flight, held, and blocked title line kept; other queued bounded to 4; indented task bodies omitted)" \
    "manual backend did not use compact title-line rendering"
  assert_contains "$out" "## In flight" "manual compact rendering omitted the in-flight section heading"
  assert_contains "$out" "- [ ] compact-startup - Compact startup digest" \
    "manual compact rendering omitted the in-flight title line"
  assert_contains "$out" "(hold: captain choice pending) (hold-kind: captain)" \
    "manual compact rendering omitted hold metadata"
  assert_contains "$out" "blocked-by: compact-startup - waits for implementation" \
    "manual compact rendering omitted blocker metadata"
  assert_contains "$out" "- [ ] held-queued - Held queued work" \
    "manual compact rendering dropped a held queued title line"
  assert_not_contains "$out" "OVERSIZED-BODY-LINE" "manual compact digest leaked an in-flight task body"
  assert_not_contains "$out" "QUEUED-BODY-LINE" "manual compact digest leaked a queued task body"
  assert_not_contains "$out" "DONE-ROW-LINE" "manual compact digest listed a done row at startup"
  assert_not_contains "$out" "## Done" "manual compact digest printed the done heading it never fills"
  assert_contains "$out" "- [ ] plain-4 - Plain queued item 4" \
    "manual compact rendering dropped a queued title line inside its bound"
  assert_not_contains "$out" "- [ ] plain-5 - Plain queued item 5" \
    "manual compact rendering did not bound its plain queued listing"
  assert_contains "$out" "(shown 1 in-flight, 2 held or blocked queued, 4 of 25 other queued title line(s); 1 done row(s) omitted)" \
    "manual compact rendering did not report its bound accounting"
  assert_contains "$out" "(21 more queued - raise FM_SESSION_START_QUEUED_LIMIT or read data/backlog.md for the rest)" \
    "manual compact rendering did not disclose an exact queued remainder"
  assert_contains "$out" "or data/backlog.md" "manual compact digest omitted the data/backlog.md full-body pointer"

  pass "manual backlog rendering drops done rows, keeps every held or blocked title line, and bounds the rest"
}

test_backlog_compact_tasks_axi_unavailable_uses_manual_fallback() {
  local rec root home fakebin out
  rec=$(new_world backlog-compact-unavailable)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  write_long_body_backlog "$home/data/backlog.md"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "compact backlog listing (tasks-axi unavailable or incompatible; done rows omitted;" \
    "unavailable tasks-axi did not fall back to compact title-line rendering"
  assert_contains "$out" "- [ ] compact-startup - Compact startup digest" \
    "unavailable tasks-axi fallback omitted a backlog title line"
  assert_not_contains "$out" "OVERSIZED-BODY-LINE" "unavailable tasks-axi fallback leaked an in-flight task body"
  assert_not_contains "$out" "DONE-ROW-LINE" "unavailable tasks-axi fallback listed a done row at startup"

  pass "unavailable or incompatible tasks-axi falls back to compact manual backlog rendering"
}

# --- runtime bound -----------------------------------------------------------
#
# The digest runs on a session-open hook that blocks session initialization, so
# it must have a guaranteed upper bound. These cases drive REAL processes that
# really hang, and assert the outcome the hook depends on: whatever the digest
# already emitted survives, the agent is told exactly what it never saw, and
# the command still exits 0 so the session can open.

# make_hanging_tool <fakebin> <name>: a real, unkillable-by-timeout-alone
# subprocess of the digest. `git` is the honest choice - the bootstrap stage
# shells out to it - and it also proves the bound reaches a GRANDCHILD, because
# bootstrap runs it inside its own command substitution.
make_hanging_tool() {
  local fakebin=$1 name=$2
  cat > "$fakebin/$name" <<'SH'
#!/usr/bin/env bash
trap '' TERM
sleep 600
SH
  chmod +x "$fakebin/$name"
}

make_term_escalating_timeout() {
  local fakebin=$1
  cat > "$fakebin/timeout" <<'SH'
#!/usr/bin/env perl
use strict;
use warnings;
(shift @ARGV) eq '-k' or exit 64;
my $kill_after = shift @ARGV;
my $seconds = shift @ARGV;
my $pid = fork;
defined $pid or die "fork failed";
if (!$pid) {
  setpgrp(0, 0);
  exec @ARGV;
}
local $SIG{ALRM} = sub {
  kill 'TERM', -$pid;
  select undef, undef, undef, $kill_after;
  kill 'KILL', -$pid;
  waitpid $pid, 0;
  exit 137;
};
alarm $seconds;
waitpid $pid, 0;
alarm 0;
exit($? >> 8);
SH
  chmod +x "$fakebin/timeout"
}

test_runtime_bound_truncates_loudly_and_exits_zero() {
  local rec root home fakebin out status=0 stray mechanism
  rec=$(new_world runtime-bound)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  make_hanging_tool "$fakebin" git

  mechanism=$(FM_TIMEOUT_MECHANISM_OVERRIDE=bash bash -c '. "$1"; fm_timeout_mechanism' \
    _ "$ROOT/bin/fm-timeout-lib.sh")
  [ "$mechanism" = bash ] || fail "the forced pure-Bash timeout fixture selected '$mechanism'"

  out=$(FM_TIMEOUT_MECHANISM_OVERRIDE=bash FM_SESSION_START_TIMEOUT=30 FM_STARTUP_NETWORK_TIMEOUT=2 \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH") || status=$?

  expect_code 0 "$status" "a truncated session start must still exit 0 so the session can open"
  assert_contains "$out" "SESSION START - $home" "the truncated digest lost the output it had already produced"
  assert_contains "$out" "LOCK" "the truncated digest lost a stage that had completed"
  assert_contains "$out" "STARTUP TRUNCATED - SESSION START HIT ITS" "a truncated session start did not say so"
  assert_contains "$out" "RUNTIME BOUND" "the truncation banner did not name the bound it hit"
  assert_contains "$out" 'stopped during the "bootstrap" stage' "the truncation banner did not name the incomplete stage"
  assert_contains "$out" "RECONCILE these stages" "the truncation banner did not tell the agent what to reconcile"
  assert_contains "$out" "wake-queue supervision-instructions read-once fleet-state network-checks context next-step" \
    "the truncation banner did not list every stage that never ran"
  assert_not_contains "$out" "NEXT STEP" "a truncated digest claimed to have reached its closing reminder"
  assert_absent "$home/state/.session-start-complete" \
    "a truncated startup recorded itself as complete"

  # The bound must reach the whole process group: a hung grandchild that
  # outlives the digest would keep holding whatever the digest was waiting on.
  # There are now TWO bounds, deliberately independent - the digest's, and the
  # deferred network stage's own - because a truncated digest must not kill work
  # it was never waiting for. So the guarantee asserted here is the one that
  # actually matters: once BOTH deadlines have passed, nothing hung is left.
  FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_STARTUP_NETWORK_TIMEOUT=2 \
    "$ROOT/bin/fm-startup-network.sh" wait 30 >/dev/null || true
  sleep 1
  stray=$(pgrep -f "$fakebin/git" 2>/dev/null | wc -l | tr -d ' ')
  [ "$stray" -eq 0 ] || fail "the runtime bound left $stray hung subprocess(es) behind"

  status=0
  FM_TIMEOUT_MECHANISM_OVERRIDE=bash bash -c \
    '. "$1"; fm_run_timed 2 bash -c "exit 137"' _ "$ROOT/bin/fm-timeout-lib.sh" || status=$?
  expect_code 137 "$status" "pure-Bash natural command exit 137"

  pass "the pure-Bash watchdog bounds session start, kills its hung grandchild, and emits the truncation contract"
}

test_portable_timeout_escalates_term_resistant_process() {
  local fakebin="$TMP_ROOT/portable-kill-after" driver status=0
  mkdir -p "$fakebin"
  make_term_escalating_timeout "$fakebin"
  driver="$TMP_ROOT/portable-kill-after-driver.sh"
  cat > "$driver" <<'SH'
#!/usr/bin/env bash
. "$1"
shift
fm_run_timed 1 "$@"
SH
  chmod +x "$driver"

  perl -e '
    my $pid = fork;
    die "fork failed" unless defined $pid;
    if (!$pid) { setpgrp(0, 0); exec @ARGV }
    local $SIG{ALRM} = sub { kill "KILL", -$pid; waitpid $pid, 0; exit 99 };
    alarm 5;
    waitpid $pid, 0;
    exit($? >> 8);
  ' env PATH="$fakebin:$BASE_PATH" "$driver" "$ROOT/bin/fm-timeout-lib.sh" \
    perl -e '$SIG{TERM} = "IGNORE"; sleep 600' || status=$?

  expect_code 124 "$status" "portable timeout TERM-resistant escalation"
  status=0
  env PATH="$fakebin:$BASE_PATH" "$driver" "$ROOT/bin/fm-timeout-lib.sh" \
    bash -c 'exit 137' || status=$?
  expect_code 137 "$status" "natural command exit 137"
  pass "the portable timeout path force-kills a command that ignores TERM"
}

test_runtime_bound_leaves_a_healthy_digest_untouched() {
  local rec root home fakebin out
  rec=$(new_world runtime-bound-healthy)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  # The banner line itself, not the phrase: the read-once contract names the
  # banner as the condition that voids it, and that mention is not a banner.
  assert_not_contains "$out" "STARTUP TRUNCATED - SESSION START HIT ITS" \
    "a digest that finished in time reported itself truncated"
  assert_contains "$out" "NEXT STEP" "a digest that finished in time lost its closing reminder"
  assert_absent "${TMPDIR:-/tmp}/fm-session-start-stage" "the stage breadcrumb leaked a fixed-name file"

  pass "a session start inside its budget prints no truncation banner"
}

test_runtime_bound_leaves_harness_ancestry_headroom() {
  local rec root home fakebin nest out
  rec=$(new_world runtime-bound-ancestry)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"

  # Only ONE pid in the whole tree is the harness, and it sits at the very top.
  # fm-session-lock-lib.sh walks a BOUNDED sixteen parents to find it, and the
  # runtime bound spends some of that budget on its own wrapper processes, so
  # this pins that the budget still reaches a realistically deep session.
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
pid=
previous=
for argument in "$@"; do
  [ "$previous" = -p ] && pid=$argument
  previous=$argument
done
case "$*" in
  *"comm="*)
    if [ "$pid" = "${FM_FAKE_HARNESS_PID:-}" ]; then printf '%s\n' /usr/local/bin/claude
    else printf '%s\n' /bin/bash; fi
    ;;
  *"args="*)
    if [ "$pid" = "${FM_FAKE_HARNESS_PID:-}" ]; then printf '%s\n' claude
    else printf '%s\n' bash; fi
    ;;
  *"ppid="*) /bin/ps -o ppid= -p "$pid" ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fakebin/ps"

  # Each level forks rather than execs, so the counter really is process depth.
  nest="$home/nest.sh"
  cat > "$nest" <<'SH'
#!/usr/bin/env bash
set -u
levels=$1
shift
if [ "$levels" -gt 0 ]; then
  bash "$0" $((levels - 1)) "$@"
  exit $?
fi
exec "$@"
SH
  chmod +x "$nest"

  # shellcheck disable=SC2016 # $$ must expand in the launched shell, not here.
  out=$(env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$root" PATH="$fakebin:$BASE_PATH" \
    bash -c 'export FM_FAKE_HARNESS_PID=$$; exec "$1" 8 "$2"' _ "$nest" "$SESSION_START")

  assert_contains "$out" "lock acquired: harness pid" \
    "the runtime bound's wrapper processes pushed the harness out of the bounded ancestry walk"
  assert_not_contains "$out" "READ-ONLY SESSION" \
    "a session start eight shells below its harness was wrongly refused the lock"

  pass "the runtime bound leaves enough ancestry headroom for a deeply nested session to take the lock"
}

# --- context re-emit (--reemit) ----------------------------------------------

test_reemit_cue_survives_the_hook_output_preview() {
  local rec root home fakebin reemit normal head2k
  rec=$(new_world reemit-cue)
  IFS='|' read -r root home fakebin <<FIXTURE
$rec
FIXTURE
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  mkdir -p "$home/data"
  awk 'BEGIN { for (i = 0; i < 400; i++) printf "preference line %04d padding padding padding\n", i }' > "$home/data/captain.md"

  normal=$(FM_FAKE_HARNESS_PID=$$ run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_not_contains "$normal" "RE-EMIT CUE" "a normal start printed the re-emit cue"

  reemit=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_FAKE_HARNESS_PID=$$ PATH="$fakebin:$BASE_PATH" \
    env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    "$SESSION_START" --reemit)
  [ "${#reemit}" -gt 10000 ] || fail "re-emit fixture did not exceed the hook output limit"
  head2k=$(printf '%s' "$reemit" | head -c 2000)
  assert_contains "$head2k" "RE-EMIT CUE" "the re-emit cue is not inside the first 2000 characters"
  assert_contains "$head2k" "Full output saved to" "the re-emit cue does not point at the saved output"

  pass "--reemit puts its read cue in the first 2000 characters and a normal start omits it"
}

test_reemit_skips_startup_sweeps_but_keeps_the_wake_drain() {
  local rec root home fakebin network_report reemit sequence generation queue before last_sequence expected remaining
  rec=$(new_world reemit)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  mkdir -p "$home/other-secondmate/state"
  fm_write_secondmate_meta "$home/state/sm-r.meta" "$home/other-secondmate" "firstmate:fm-sm-r" alpha
  append_wake "$home/state" signal task-r "done: queued after startup" || fail "seed wake failed"

  # A full startup reconciles the secondmate sweep and reports it.
  FM_FAKE_HARNESS_PID=$$ run_session_start "$home" "$root" "$fakebin:$BASE_PATH" >/dev/null
  wait_for_network_stage "$home" "$root" \
    || fail "the full startup fixture's deferred network stage never published"
  network_report=$(network_stage_report "$home" "$root")
  assert_contains "$network_report" "SECONDMATE_LIVENESS" \
    "the full startup fixture did not exercise a mutating sweep"

  cp "$ROOT/UPGRADING.md" "$root/UPGRADING.md"
  rm -f "$home/config/fleet-ledger"
  append_wake "$home/state" signal task-r "done: queued after the re-emit too" || fail "seed second wake failed"
  reemit=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_FAKE_HARNESS_PID=$$ PATH="$fakebin:$BASE_PATH" \
    env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    "$SESSION_START" --reemit)

  [ ! -e "$home/data/upgrades" ] || fail 'context re-emit offered upgrades'
  [ ! -e "$home/config/fleet-ledger" ] || fail 'context re-emit enabled publication'
  assert_contains "$reemit" "SESSION START (CONTEXT RE-EMIT) - $home" "--reemit did not label itself"
  assert_not_contains "$reemit" "SECONDMATE_LIVENESS" "--reemit repeated a mutating sweep startup already ran"
  assert_contains "$reemit" "done: queued after the re-emit too" "--reemit did not drain the wake queue"
  queue="$home/state/.wake-queue"
  [ -s "$queue" ] || fail "--reemit removed the wake before its handling acknowledgement"
  sequence=$(awk -F '\t' '$3 == "signal" && $4 == "task-r" && $5 == "done: queued after the re-emit too" { print $2 }' <<< "$reemit")
  case "$sequence" in ''|*[!0-9]*) fail "--reemit did not present the expected queued signal" ;; esac
  generation=$(sed -n "s/^WAKE_ACK_REQUIRED:.*--ack $sequence --recovery-generation \([A-Za-z0-9._-]*\).*/\1/p" <<< "$reemit")
  [ -n "$generation" ] || fail "--reemit omitted the generation-bound wake acknowledgement"
  before=$(cat "$queue")
  last_sequence=$(awk -F '\t' '$2 + 0 > last { last = $2 + 0 } END { print last }' <<< "$before")
  expected=$(awk -F '\t' -v ack="$sequence" '$2 != ack' <<< "$before")
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_FAKE_HARNESS_PID="$$" PATH="$fakebin:$BASE_PATH" \
    "$ROOT/bin/fm-wake-drain.sh" --ack "$sequence" \
    --recovery-generation "$generation" || fail "--reemit wake acknowledgement failed"
  remaining=''
  if [ -f "$queue" ]; then
    remaining=$(awk -F '\t' -v last="$last_sequence" '$2 + 0 <= last' "$queue")
  fi
  assert_equals "$expected" "$remaining" "--reemit acknowledgement did not remove exactly its queued signal"
  assert_contains "$reemit" "CONTEXT" "--reemit dropped the context digest"
  assert_contains "$reemit" "FLEET STATE" "--reemit dropped the fleet-state digest"
  assert_contains "$reemit" "NEXT STEP" "--reemit dropped the closing reminder"

  pass "--reemit reprints the digest without repeating startup's mutating sweeps and still drains queued wakes"
}

test_codex_unreachable_reset_sources_do_not_claim_instruction_refresh() {
  local rec root home fakebin startup baseline clear_out compact_out
  rec=$(new_world codex-instruction-refresh)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_harness "$fakebin" codex
  printf '%s\n' 'CODEX_TEST_INSTRUCTION=original' > "$root/AGENTS.md"

  startup=$(run_named_harness_session_start codex "$home" "$root" "$fakebin:$BASE_PATH" --source startup)
  assert_contains "$startup" "primary harness: codex" "codex fixture did not select the codex run tier"
  baseline=$(cat "$home/state/.session-start-agents-baseline")
  printf '%s\n' 'CODEX_TEST_INSTRUCTION=updated' > "$root/AGENTS.md"

  clear_out=$(run_named_harness_session_start codex "$home" "$root" "$fakebin:$BASE_PATH" --reemit --source clear)
  compact_out=$(run_named_harness_session_start codex "$home" "$root" "$fakebin:$BASE_PATH" --reemit --source compact)
  assert_not_contains "$clear_out" "CURRENT AGENTS.md - INSTRUCTION REFRESH" \
    "Codex clear claimed an instruction-refresh channel unavailable to the tracked transport"
  assert_not_contains "$compact_out" "CURRENT AGENTS.md - INSTRUCTION REFRESH" \
    "Codex compact claimed an instruction-refresh channel unavailable to the tracked transport"
  [ "$(cat "$home/state/.session-start-agents-baseline")" = "$baseline" ] \
    || fail "an unsupported Codex rebuild rewrote the true-start baseline"

  pass "Codex reset sources do not claim an unavailable instruction-refresh channel"
}

test_agents_baseline_requires_sha256_and_successful_completion() {
  local rec root home fakebin compact_out
  rec=$(new_world agents-baseline-failures)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_harness "$fakebin" codex
  printf '%s\n' 'AGENTS_SHA_TEST=original' > "$root/AGENTS.md"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fakebin/shasum"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fakebin/sha256sum"
  chmod +x "$fakebin/shasum" "$fakebin/sha256sum"

  FM_FAKE_HARNESS=codex run_codex_session_start "$home" "$root" "$fakebin:$BASE_PATH" --source startup >/dev/null
  assert_absent "$home/state/.session-start-agents-baseline" \
    "startup recorded a non-SHA-256 instruction baseline when both SHA-256 tools failed"
  printf '%s\n' 'AGENTS_SHA_TEST=updated' > "$root/AGENTS.md"
  compact_out=$(FM_FAKE_HARNESS=codex run_codex_session_start "$home" "$root" "$fakebin:$BASE_PATH" --reemit --source compact)
  assert_not_contains "$compact_out" "CURRENT AGENTS.md - INSTRUCTION REFRESH" \
    "Codex cannot claim an unsupported instruction-refresh channel"

  rm -f "$fakebin/shasum" "$fakebin/sha256sum" "$home/state/.session-start-complete"
  cat > "$fakebin/mv" <<SH
#!/usr/bin/env bash
case "\${*: -1}" in
  "$home/state/.session-start-complete") exit 1 ;;
esac
exec /bin/mv "\$@"
SH
  chmod +x "$fakebin/mv"
  FM_FAKE_HARNESS=codex run_codex_session_start "$home" "$root" "$fakebin:$BASE_PATH" --source startup >/dev/null
  assert_absent "$home/state/.session-start-complete" \
    "startup published completion despite the atomic completion write failure"
  assert_absent "$home/state/.session-start-agents-baseline" \
    "startup recorded an instruction baseline after completion publication failed"

  pass "instruction baselines require SHA-256 and successful startup completion"
}

test_reemit_keeps_repair_ownership_with_the_lock_holder() {
  local rec root home fakebin reemit readonly_out holder_pid
  rec=$(new_world reemit-tangle)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  git -C "$root" checkout -q -B fm/reemit-tangle

  reemit=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$root" PATH="$fakebin:$BASE_PATH" \
    env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    "$SESSION_START" --reemit)

  # A re-emit skips the sweeps because it ALREADY ran them, not because it lacks
  # the lock, so it must still own repair rather than deferring to a lock holder.
  assert_contains "$reemit" "restore the primary with: git -C $root checkout main" \
    "--reemit disowned a repair it is entitled to perform"
  assert_not_contains "$reemit" "must leave restore work to the session holding the fleet lock" \
    "--reemit misreported itself as an unlocked read-only session"

  rm -f "$home/state/.lock"
  sleep 300 &
  holder_pid=$!
  printf '%s\n' "$holder_pid" > "$home/state/.lock"
  readonly_out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$root" PATH="$fakebin:$BASE_PATH" \
    env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    "$SESSION_START" --reemit)
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true

  assert_contains "$readonly_out" "READ-ONLY SESSION" \
    "--reemit assumed lock ownership instead of re-verifying it"
  assert_contains "$readonly_out" "must leave restore work to the session holding the fleet lock" \
    "a lock-refused --reemit still claimed repair ownership"

  pass "--reemit re-verifies lock ownership and keeps repair ownership with whoever holds it"
}

# --- fleet-state digest: no in-flight tasks ----------------------------------

test_fleet_digest_empty_fleet() {
  local rec root home fakebin out
  rec=$(new_world empty-fleet)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_contains "$out" "(none)" "empty fleet did not report (none) for in-flight tasks"
  assert_contains "$out" "absent" "empty fleet's AFK section did not report absent"

  pass "an empty fleet reports (none) for in-flight tasks and an absent AFK flag"
}

test_next_step_sources_x_mode_cadence() {
  local rec root home fakebin out
  rec=$(new_world next-step-x)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  fm_fake_exit0 "$fakebin" curl jq
  printf 'FMX_PAIRING_TOKEN=tok-next-step\n' > "$home/.env"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "FMX: X mode on" "bootstrap did not activate X mode"
  assert_contains "$out" "SUPERVISION OPERATING INSTRUCTIONS - primary harness: claude" "supervision block missing"
  assert_contains "$out" "- X mode: active" "supervision block did not mention X cadence"
  assert_contains "$out" "Follow the supervision operating instructions block above" "next step did not point back to the emitted supervision block"

  pass "session start emits X-mode cadence guidance in the harness supervision block"
}

test_next_step_afk_delegates_to_daemon() {
  local rec root home fakebin out
  rec=$(new_world next-step-afk)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  : > "$home/state/.afk"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "away-mode supervision is active" "AFK digest did not report away mode"
  assert_contains "$out" "Away mode is active" "next step did not switch to AFK guidance"
  assert_contains "$out" "daemon owns the watcher" "next step did not delegate watcher ownership to the daemon"
  assert_contains "$out" "- Away mode: active" "supervision block did not include active AFK state"
  assert_not_contains "$out" "  bin/fm-watch-arm.sh" "AFK next step still told the agent to arm the watcher directly"

  pass "next step delegates watcher ownership to the AFK daemon"
}

test_next_step_quiet_mode_delegates_to_daemon() {
  local rec root home fakebin out
  rec=$(new_world next-step-quiet)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  printf 'quiet\n%s\n' "$(date '+%s')" > "$home/state/.afk"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "quiet-mode supervision is active" "AFK digest did not report quiet mode for a quiet-content flag"
  assert_contains "$out" "only an explicit /quiet off exits it" "AFK digest lost the explicit-only exit rule"
  assert_contains "$out" "Quiet mode is active" "next step did not switch to quiet-mode guidance"
  assert_contains "$out" "load /quiet" "next step did not name the /quiet skill"
  assert_contains "$out" "- Quiet mode: active" "supervision block did not include active quiet state"
  assert_not_contains "$out" "Away mode is active" "quiet-mode flag was misreported as away mode"
  assert_not_contains "$out" "  bin/fm-watch-arm.sh" "quiet next step still told the agent to arm the watcher directly"

  pass "next step delegates watcher ownership to the daemon in quiet mode, distinctly from away mode"
}

# A restart under daemon-backed quiet mode must not read the quiet record as
# hold-for-return: the captain is present and requested actions proceed, while
# an away record keeps its hold-for-return line.
test_quiet_record_digest_holds_nothing_for_a_return() {
  local rec root home fakebin out
  rec=$(new_world quiet-record-digest)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  FM_AFK_MODE=quiet FM_HOME="$home" "$ROOT/bin/fm-afk-contract.sh" enter >/dev/null 2>&1 || fail "quiet entry failed"
  printf 'quiet\n%s\n' "$(date '+%s')" > "$home/state/.afk"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "present - quiet mode recorded at" "AFK digest did not name the quiet record"
  assert_contains "$out" "nothing is held for a return" "AFK digest did not say the quiet record holds nothing"
  assert_contains "$out" "the quiet daemon owns the watcher" "AFK digest lost the quiet daemon line"
  assert_not_contains "$out" "hold-for-return" "AFK digest read the quiet record as hold-for-return"

  FM_HOME="$home" "$ROOT/bin/fm-afk-contract.sh" enter >/dev/null 2>&1 || fail "away entry over quiet failed"
  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_contains "$out" "present - away posture recorded at" "AFK digest did not name the away record"
  assert_contains "$out" "hold-for-return only" "AFK digest lost hold-for-return for an away record"

  pass "the AFK digest reads a quiet record as a present captain holding nothing, and an away record as hold-for-return"
}

test_next_step_afk_legacy_empty_flag_defaults_away() {
  local rec root home fakebin out
  rec=$(new_world next-step-afk-legacy)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  : > "$home/state/.afk"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "away-mode supervision is active" "a legacy empty .afk flag was not read as away mode"
  assert_contains "$out" "Away mode is active" "a legacy empty .afk flag did not drive away-mode next-step guidance"
  assert_not_contains "$out" "Quiet mode" "a legacy empty .afk flag leaked quiet-mode text"

  pass "a legacy empty .afk flag (written before mode existed) still reads as away mode"
}


test_startup_recovers_unregistered_lavish_board() {
(
  local rec root home fakebin board id out
  rec=$(new_world startup-lavish)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
# Let the lock owner use its per-process fallback for this synthetic
# harness. All listener identity probes still reach the system ps.
case "$*" in *"pid=PID"*"args=ARGS"*) exit 1 ;; esac
pid=''
previous=''
for arg in "$@"; do
  [ "$previous" = -p ] && pid=$arg
  previous=$arg
done
if [ "$pid" = "${FM_FAKE_HARNESS_PID:-}" ]; then
  case "$*" in *comm=*|*args=*) printf 'claude\n'; exit 0 ;; esac
fi
exec /bin/ps "$@"
SH
  chmod +x "$fakebin/ps"
  ln -s "$(command -v jq)" "$fakebin/jq"
  mkdir -p "$home/.lavish" "$home/sessions"
  board="$home/.lavish/review.html"
  printf '<h1>review</h1>\n' > "$board"
  export LAVISH_AXI_STATE_DIR="$home/sessions" FM_PROCEVENT_CLAIM_ROOT="$home/claims"
  export FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS=90 FM_PROCEVENT_RECONCILE_SECONDS=150 FM_SESSION_START_TIMEOUT=360
  python3 - "$board" "$LAVISH_AXI_STATE_DIR/state.json" <<'PYDATA'
import hashlib, json, sys
board, dest = sys.argv[1:]
key = hashlib.sha256(board.encode()).hexdigest()[:16]
with open(dest, 'w') as f:
    json.dump({'sessions': {key: {'file': board, 'status': 'feedback', 'pending_prompts': 1,
                                  'url': f'http://127.0.0.1:14387/session/{key}'}}}, f)
PYDATA
  cat > "$fakebin/curl" <<'SH'
#!/usr/bin/env bash
printf '{"app":"lavish-axi","state_dir":"%s","listeners":[]}\n' "$LAVISH_AXI_STATE_DIR"
SH
  cat > "$fakebin/lavish-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then echo 0.1.80; exit 0; fi
exec sleep 120
SH
  chmod +x "$fakebin/curl" "$fakebin/lavish-axi"
  fm_test_track_procevent_home "$home"
  out=$(run_named_harness_session_start claude "$home" "$root" "$fakebin:$BASE_PATH") || fail 'startup failed'
  id=$(bash "$ROOT/bin/fm-procevent-lavish.sh" source-id "$board")
  if [ ! -f "$home/state/procevent/$id.source" ]; then
    printf '%s\n' "$out" | grep -Ei 'lock|startup|watch|lavish|permission|error|fail' >&2 || :
    fail 'startup did not restore the source'
  fi
  assert_not_contains "$out" '●  STARTUP TRUNCATED -' 'startup did not finish'
  assert_not_contains "$out" 'LAVISH_WATCH: reconciliation failed' 'startup did not start the source'
  assert_contains "$out" 'unattended Lavish board' 'startup did not surface queued feedback'
  pass 'startup restores a missing board source and surfaces queued feedback'
) || fail 'startup Lavish recovery'
}

test_watcher_continues_without_primary_turns() {
(
  local world root home fakebin state keeper='' observer='' first second i
  world=$(new_world watcher-continuity)
  IFS='|' read -r root home fakebin <<< "$world"
  state="$home/state"
  trap '
    touch "$home/usage-release"
    [ -z "$observer" ] || kill -TERM "$observer" 2>/dev/null || true
    [ -n "$keeper" ] || read -r keeper 2>/dev/null < "$state/.watch-continuity.lock/pid" || true
    [ -z "$keeper" ] || kill -TERM "$keeper" 2>/dev/null || true
  ' EXIT
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  mv "$fakebin/ps" "$fakebin/ps-harness"
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *'comm='*|*'args='*|*'ppid='*) exec "${0%/*}/ps-harness" "$@" ;;
  *) exec /bin/ps "$@" ;;
esac
SH
  chmod +x "$fakebin/ps"
  export FM_POLL=1 FM_CHECK_INTERVAL=30 FM_HEARTBEAT=999999 FM_SIGNAL_GRACE=1
  export FM_BUDGETS=0
  export FM_PROC_ROOT_OVERRIDE="$home/no-proc"
  # Freeze the first side-band refresh while the watcher still has to deliver.
  cat > "$fakebin/python3" <<'SH'
#!/usr/bin/env bash
case "$1" in
  */fm_task_usage.py)
    if [ "$2" = refresh ]; then
      touch "$FM_HOME/usage-started"
      while [ ! -e "$FM_HOME/usage-release" ]; do sleep 0.1; done
      exit 0
    fi ;;
esac
exec "$FM_TEST_WATCHER_PYTHON" "$@"
SH
  chmod +x "$fakebin/python3"
  export FM_TEST_WATCHER_PYTHON
  FM_TEST_WATCHER_PYTHON=$(command -v python3)
  touch "$state/task.meta"
  LAVISH_AXI_STATE_DIR="$home/lavish" \
    run_named_harness_session_start claude "$home" "$root" "$fakebin:$BASE_PATH" > "$home/startup.out" \
    || fail "session start failed"
  i=0
  until [ -e "$home/usage-started" ] && [ -s "$state/.watch.lock/pid" ]; do
    [ "$i" -lt 200 ] || fail "startup did not launch a watcher and usage refresh"
    sleep 0.1
    i=$((i + 1))
  done
  read -r first < "$state/.watch.lock/pid" || fail "startup watcher vanished before its first wake"
  read -r keeper < "$state/.watch-continuity.lock/pid" || fail "startup has no continuity owner"
  mkdir "$home/checkpoint-tmp"
  env FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_ARM_ATTACH_POLL=2 TMPDIR="$home/checkpoint-tmp" \
    LAVISH_AXI_STATE_DIR="$home/lavish" \
    "$ROOT/bin/fm-watch-checkpoint.sh" --seconds 50 > "$home/checkpoint.out" 2>&1 &
  observer=$!
  i=0
  until grep -q "^watcher: attached pid=$first " "$home/checkpoint-tmp"/fm-watch-checkpoint.out.* 2>/dev/null; do
    [ "$i" -lt 200 ] || fail "foreground checkpoint did not attach to the startup watcher"
    sleep 0.1
    i=$((i + 1))
  done
  append_wake "$state" check continuity-test 'check: watcher continuity regression' || fail "could not queue wake"
  i=0
  until [ -s "$state/.watch.lock/pid" ] && read -r second < "$state/.watch.lock/pid" \
    && [ "$second" != "$first" ] \
    && grep -q "watcher_pid=$first.*reason=.*successor=started:$second" "$state/.watch-cycle-exits.log"; do
    [ "$i" -lt 240 ] || fail "startup watcher did not re-arm while the usage refresh was blocked"
    sleep 0.1
    i=$((i + 1))
  done
  touch "$home/usage-release"
  wait "$observer" || fail "foreground checkpoint missed the close of an attached watcher"
  observer=
  grep -q '^check: rearm-resurface$' "$home/checkpoint.out" || fail "checkpoint lost the durable wake"
  append_wake "$state" check another-continuity-test 'check: another watcher event' || fail "could not queue second wake"
  i=0
  until grep -q "watcher_pid=$second.*reason=.*successor=started:" "$state/.watch-cycle-exits.log"; do
    [ "$i" -lt 240 ] || fail "successor did not re-arm after a second wake without a primary turn"
    sleep 0.1
    i=$((i + 1))
  done
  pass "session startup arms first and successive closes re-arm even when usage reporting is blocked"
) || fail "watcher continuity during startup"
}

test_summary_scheduling_owned_by_watcher() {
  local rec root home fakebin started out
  rec=$(new_world slow-summary)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  cp -R "$ROOT/bin" "$root/bin"
  make_fake_toolchain "$fakebin"
  ln -s "$(command -v jq)" "$fakebin/jq"
  printf 'mate\n' > "$home/.fm-secondmate-home"
  make_fake_ps_claude "$fakebin"
  printf 'manual\n' > "$home/config/backlog-backend"
  started="$root/started"; out="$root/output"
  # Exercise the digest in isolation from the watcher it normally arms.
  fm_fake_exit0 "$root/bin" fm-watch-arm.sh
  cat > "$root/bin/fm-home-summary-refresh.sh" <<'SH'
#!/usr/bin/env bash
: > "$FM_TEST_SUMMARY_STARTED"
exit 1
SH
  chmod +x "$root/bin/fm-home-summary-refresh.sh"
  FM_TEST_SUMMARY_STARTED="$started" \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$root" PATH="$fakebin:$BASE_PATH" \
    FM_FAKE_HARNESS=codex FM_FAKE_HARNESS_PID="$SESSION_START_TEST_HARNESS_PID" \
    "$root/bin/fm-session-start.sh" > "$out" 2>&1 || fail 'session start failed'
  [ ! -e "$started" ] || fail 'the digest ran the owner publication command'
  assert_contains "$(cat "$out")" 'NEXT STEP' 'the startup digest did not finish'
  pass 'the context digest finishes without scheduling an owner publication'
}

test_cleanup_skips_unrelated_journals() {
  local rec root home fakebin gate entered pid i completed=0
  rec=$(new_world cleanup-unrelated)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  gate="$root/release"; entered="$root/entered"
  printf 'version=1\ntask_id=other\nprojection_id=AbCdEfGhIjKlMnOpQrStUv\n' > "$home/state/other.herdr-presentation"
  printf 'version=1\ntask_id=task\nprojection_id=AbCdEfGhIjKlMnOpQrStUv\n' > "$home/state/task.herdr-presentation"
  cat > "$fakebin/herdr" <<'SH'
#!/usr/bin/env bash
if [ "${1:-} ${2:-}" = 'workspace list' ]; then
  : > "$FM_TEST_CLEANUP_LISTED"
  printf '%s\n' '{"result":{"workspaces":[{"workspace_id":"w2","label":"└ task · p:AbCdEfGhIjKlMnOpQrStUv"}]}}'
else
  exit 1
fi
SH
  cat > "$fakebin/grep" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *other.herdr-presentation*)
    : > "$FM_TEST_CLEANUP_ENTERED"
    while [ ! -e "$FM_TEST_CLEANUP_GATE" ]; do sleep 0.1; done ;;
esac
exec /usr/bin/grep "$@"
SH
  chmod +x "$fakebin/herdr" "$fakebin/grep"
  FM_HOME="$home" FM_BACKEND=herdr FM_HERDR_SESSION=test PATH="$fakebin:$BASE_PATH" \
    FM_TEST_CLEANUP_GATE="$gate" FM_TEST_CLEANUP_ENTERED="$entered" FM_TEST_CLEANUP_LISTED="$root/listed" \
    "$ROOT/bin/fm-herdr-session-cleanup.sh" >/dev/null 2>&1 &
  pid=$!
  for i in $(seq 1 150); do
    if ! kill -0 "$pid" 2>/dev/null; then completed=1; break; fi
    sleep 0.1
  done
  : > "$gate"
  wait "$pid" || fail 'cleanup failed'
  [ -e "$root/listed" ] || fail 'cleanup did not enumerate workspaces'
  [ "$completed" -eq 1 ] || fail 'an unrelated journal blocked cleanup'
  [ ! -e "$entered" ] || fail 'cleanup read the unrelated journal'
  [ -e "$home/state/other.herdr-presentation" ] || fail 'cleanup removed an unrelated journal'
  pass 'unrelated slow journals do not block cleanup'
}

case "${FM_SESSION_START_CASE:-}" in
  fleet-digest) test_status_tail_bounding; exit 0 ;;
  pending-board) test_pending_board_results_reach_successor_digest; exit 0 ;;
  startup-lavish) test_startup_recovers_unregistered_lavish_board; exit $? ;;
  configuration) test_configuration_first_start_and_later_request; exit 0 ;;
  context-digest) test_context_digest_absent_empty_present; exit 0 ;;
  fleet-ledger)
    test_fleet_ledger_enabled_on_locked_start
    test_lock_refusal_read_only_path
    test_reemit_skips_startup_sweeps_but_keeps_the_wake_drain
    exit 0 ;;
  lock-concurrency) test_session_lock_concurrent_single_winner; exit 0 ;;
  secondmate-relaunch) test_deferred_relaunch_is_always_reported; test_session_start_preserves_proven_bare_shell_recovery; test_session_start_relaunches_herdr_husk_secondmate; exit 0 ;;
  tasks-axi-compatibility) test_tasks_axi_compatibility_is_probed_once; exit 0 ;;
  outcome-tail-seed) test_session_start_seeds_the_outcome_display_tail_while_away; exit 0 ;;
  runtime-bound) test_runtime_bound_truncates_loudly_and_exits_zero; exit 0 ;;
  inactive-reconcile-held) test_inactive_reconcile_never_blocks_the_digest; exit 0 ;;
  inactive-reconcile-wake) test_inactive_reconcile_delivers_wake; exit 0 ;;
  network-auth)
    test_unreachable_network_never_blocks_the_digest
    test_deferred_result_reaches_the_agent_when_the_digest_cannot_print_it
    exit 0 ;;
  '') ;;
  *) fail 'unknown focused session-start case' ;;
esac

session_cases=(
  test_summary_scheduling_owned_by_watcher
  test_cleanup_skips_unrelated_journals
  test_fleet_ledger_enabled_on_locked_start
  test_watcher_continues_without_primary_turns
  test_configuration_first_start_and_later_request
  test_context_digest_absent_empty_present
  test_lock_refusal_read_only_path
  test_lock_refusal_names_the_pending_relay_handoff
  test_lock_write_failure_read_only_path
  test_trace_context_effective_state_is_frozen_after_lock
  test_session_lock_concurrent_single_winner
  test_output_ordering_diagnostics_lead
  test_pending_board_results_reach_successor_digest
  test_startup_recovers_unregistered_lavish_board
  test_read_once_contract_is_stated_once_before_its_subject
  test_herdr_backend_diagnostics_follow_real_session_start
  test_deferred_relaunch_is_always_reported
  test_inactive_reconcile_never_blocks_the_digest
  test_inactive_reconcile_delivers_wake
  test_unreachable_network_never_blocks_the_digest
  test_deferred_result_reaches_the_agent_when_the_digest_cannot_print_it
  test_read_only_session_declares_skipped_network_checks
  test_tasks_axi_compatibility_is_probed_once
  test_session_start_preserves_transiently_unreadable_tmux
  test_session_start_preserves_proven_bare_shell_recovery
  test_session_start_relaunches_herdr_husk_secondmate
  test_status_tail_bounding
  test_status_tail_line_cap
  test_orphan_status_logs_are_printed
  test_endpoint_liveness_tmux
  test_endpoint_liveness_herdr
  test_endpoint_read_death_is_isolated_and_reported
  test_endpoint_read_hang_is_bounded_and_reported
  test_endpoint_bound_rejects_padded_zero
  test_perl_timeout_fallback_reports_signal_death_nonzero
  test_abnormal_digest_death_banners_and_exits_zero
  test_composition_invokes_real_scripts
  test_native_receiver_keeps_startup_wakes
  test_startup_keeps_active_work_ahead_of_deferred_records
  test_native_startup_and_reemit_keep_the_full_appendix
  test_local_operation_startup_holds_only_remote_replies
  test_locked_startup_surfaces_open_primary_actions
  test_defer_paused_retries_interrupted_publication
  test_session_start_seeds_the_outcome_display_tail_while_away
  test_backlog_compact_tasks_axi_omits_bodies_and_keeps_metadata
  test_backlog_queued_bound_discloses_its_remainder
  test_backlog_compact_manual_backend_skips_indented_bodies
  test_backlog_compact_tasks_axi_unavailable_uses_manual_fallback
  test_fleet_digest_empty_fleet
  test_next_step_sources_x_mode_cadence
  test_next_step_afk_delegates_to_daemon
  test_next_step_quiet_mode_delegates_to_daemon
  test_quiet_record_digest_holds_nothing_for_a_return
  test_next_step_afk_legacy_empty_flag_defaults_away
  test_runtime_bound_truncates_loudly_and_exits_zero
  test_portable_timeout_escalates_term_resistant_process
  test_runtime_bound_leaves_a_healthy_digest_untouched
  test_runtime_bound_leaves_harness_ancestry_headroom
  test_reemit_skips_startup_sweeps_but_keeps_the_wake_drain
  test_reemit_cue_survives_the_hook_output_preview
  test_codex_unreachable_reset_sources_do_not_claim_instruction_refresh
  test_agents_baseline_requires_sha256_and_successful_completion
  test_reemit_keeps_repair_ownership_with_the_lock_holder
)
selected_session_case=${FM_SESSION_START_SINGLE_CASE:-${FM_TEST_ONLY:-}}
if [ -n "$selected_session_case" ]; then
  for test_case in "${session_cases[@]}"; do
    if [ "$test_case" = "$selected_session_case" ]; then
      "$test_case"
      exit 0
    fi
  done
  fail "unknown session-start test: $selected_session_case"
fi

session_pids=()
for test_case in "${session_cases[@]}"; do
  FM_SESSION_START_SINGLE_CASE="$test_case" bash "$0" &
  session_pids+=("$!")
  if [ "${#session_pids[@]}" -eq 4 ]; then
    session_status=0
    for session_pid in "${session_pids[@]}"; do
      wait "$session_pid" || session_status=1
    done
    session_pids=()
    [ "$session_status" -eq 0 ] || fail "session-start case failed"
  fi
done
session_status=0
for session_pid in "${session_pids[@]}"; do
  wait "$session_pid" || session_status=1
done
[ "$session_status" -eq 0 ] || fail "session-start case failed"

echo "# fm-session-start.test.sh: all assertions passed"
