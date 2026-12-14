#!/usr/bin/env bash
# Process budget per harness hook invocation.
#
# Every Claude and Codex hook runs on each tool call, prompt or turn of every
# live session, so each process it starts is paid hundreds of times a minute
# across a fleet. This suite builds an isolated primary home with registered
# clones and linked worktrees, plus a linked task worktree, and counts the
# processes one invocation of each hook creates with tests/fm-hook-cost-probe.py.
# A count above its budget fails. Each budget sits between the count before the
# hook's per-call work was cut and the count after, so a regression to the old
# shape fails while the current one passes. Before -> after on this fixture:
# write-checked Bash 36 -> 14, Read 35 -> 13, subagent guard 10 -> 1, primary
# prompt 40 -> 26, worker prompt 12 -> 4, primary host mirror 79 -> 65, worker
# host mirror 20 -> 5, Codex primary prompt 49 -> 38.
# Each hook's own suite proves its decisions; this one only counts processes.
#
# The probe needs strace, so hosts without it (macOS) report a capability skip.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

PROBE="$ROOT/tests/fm-hook-cost-probe.py"
if ! command -v strace >/dev/null 2>&1 || [ "$(uname -s)" != Linux ]; then
  printf 'skip: hook cost budget: strace process tracing absent\n'
  exit 0
fi
for tool in git jq node python3; do
  command -v "$tool" >/dev/null 2>&1 || { printf 'skip: hook cost budget: %s absent\n' "$tool"; exit 0; }
done

fm_git_identity fmtest fmtest@example.invalid
TMP_ROOT=$(fm_test_tmproot fm-hook-cost-budget)
PRIMARY="$TMP_ROOT/primary"
WORKER="$TMP_ROOT/worker"
USERHOME="$TMP_ROOT/userhome"
SCRATCH="$TMP_ROOT/tmp"
DIAG="$TMP_ROOT/diag"
PAY="$TMP_ROOT/pay"
HARNESS="$TMP_ROOT/harness"
mkdir -p "$PRIMARY" "$USERHOME" "$SCRATCH" "$DIAG" "$PAY" "$HARNESS"

# A plain primary checkout holding the tracked hook surface of this tree.
git init -q "$PRIMARY" || fm_test_setup_failed 'primary repository'
(cd "$ROOT" && git ls-files -z -- AGENTS.md bin .codex .claude | tar --null -T - -cf -) | tar -xf - -C "$PRIMARY" \
  || fm_test_setup_failed 'primary copy'
if ! { git -C "$PRIMARY" add -A && git -C "$PRIMARY" commit -q -m fixture; }; then
  fm_test_setup_failed 'primary commit'
fi
mkdir -p "$PRIMARY/state" "$PRIMARY/data" "$PRIMARY/config" "$PRIMARY/projects"

# Registered clones with linked worktrees, the shape whose per-call listing
# used to cost processes per clone.
for spec in alpha:3 beta:2 gamma:1 delta:0; do
  name=${spec%%:*} count=${spec##*:}
  if ! { git init -q "$PRIMARY/projects/$name" && git -C "$PRIMARY/projects/$name" commit -q --allow-empty -m init; }; then
    fm_test_setup_failed "project $name"
  fi
  i=0
  while [ "$i" -lt "$count" ]; do
    git -C "$PRIMARY/projects/$name" worktree add -q -b "w$i" "$TMP_ROOT/wt/$name-$i" >/dev/null 2>&1 \
      || fm_test_setup_failed "worktree $name-$i"
    i=$((i + 1))
  done
done
git -C "$PRIMARY" worktree add -q -b worker "$WORKER" >/dev/null 2>&1 || fm_test_setup_failed 'worker worktree'
mkdir -p "$WORKER/state"

# The session must own the home's lock through a harness-named ancestor, as a
# real primary does, so the hooks take their in-scope paths.
ln -s "$(command -v bash)" "$HARNESS/claude"

SID=11111111-2222-3333-4444-555555555555
payload() {  # <name> <json with CWD placeholders>
  printf '%s' "${2//CWD/$PRIMARY}" > "$PAY/$1.json"
}
payload bash-ls '{"session_id":"'$SID'","cwd":"CWD","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"ls -la","description":"d"}}'
payload bash-git '{"session_id":"'$SID'","cwd":"CWD","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"git status --short","description":"d"}}'
payload read '{"session_id":"'$SID'","cwd":"CWD","hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{"file_path":"CWD/AGENTS.md"}}'
payload prompt '{"session_id":"'$SID'","transcript_path":"/nonexistent/'$SID'.jsonl","cwd":"CWD","hook_event_name":"UserPromptSubmit","prompt_id":"p1","prompt":"please check the status of the fleet"}'

# measure <root> <payload> <command...>: print the probe's processes count.
measure() {
  local root=$1 data=$2 scope='' out
  shift 2
  [ "$root" = "$WORKER" ] && scope="$TMP_ROOT/worker-scope"
  # shellcheck disable=SC2016 # The inner script expands its own arguments.
  out=$(cd "$root" && env -i HOME="$USERHOME" PATH="$PATH" LANG=C.UTF-8 TMPDIR="$SCRATCH" \
    FM_DIAGNOSTICS_HOME="$DIAG" FM_TEST_SEAM=1 FM_PRETOOL_DIAG_LOCK_DIR="$SCRATCH" \
    ${scope:+FM_WORKER_PROCESS_SCOPE="$scope"} CLAUDE_PROJECT_DIR="$root" \
    "$HARNESS/claude" -c 'echo "$$" > "$1/state/.lock"; shift; python3 -I "$@"; exit $?' \
    _ "$PRIMARY" "$PROBE" --runs 0 --stdin "$PAY/$data.json" -- "$@" 2>/dev/null) || return 1
  case "$out" in processes=*) out=${out#processes=}; printf '%s\n' "${out%% *}" ;; *) return 1 ;; esac
}

# budget <label> <ceiling> <root> <payload> <command...>
budget() {
  local label=$1 ceiling=$2 root=$3 data=$4 count
  shift 4
  # The diagnostic log checks its size on about one write in 64, which costs
  # two processes; one count over the ceiling is measured again before it fails.
  if count=$(measure "$root" "$data" "$@") && [ "$count" -gt "$ceiling" ]; then
    count=$(measure "$root" "$data" "$@") || count=''
  fi
  if [ -z "$count" ]; then
    fm_test_fail "$label: the probe could not measure the hook" '' continue
    FAILED=1
  elif [ "$count" -le "$ceiling" ]; then
    pass "$label: $count processes per invocation (budget $ceiling)"
  else
    fm_test_fail "$label: $count processes per invocation exceeds its budget of $ceiling" '' continue
    FAILED=1
  fi
}

FAILED=0

codex_command() {  # <event> <group> <hook>
  python3 -c 'import json,sys; h=json.load(open(sys.argv[1]))["hooks"]; print(h[sys.argv[2]][int(sys.argv[3])]["hooks"][int(sys.argv[4])]["command"])' \
    "$PRIMARY/.codex/hooks.json" "$@"
}

budget 'primary Claude pretool, write-checked Bash' 18 "$PRIMARY" bash-git "$PRIMARY/bin/fm-pretool-check.sh" --claude
budget 'primary Claude pretool, Read' 16 "$PRIMARY" read "$PRIMARY/bin/fm-pretool-check.sh" --claude
budget 'primary Claude subagent guard, ordinary tool' 2 "$PRIMARY" bash-ls "$PRIMARY/bin/fm-subagent-pretool-check.sh" --claude
budget 'worker Claude subagent guard, ordinary tool' 2 "$WORKER" bash-ls "$WORKER/bin/fm-subagent-pretool-check.sh" --claude
budget 'primary Claude prompt' 30 "$PRIMARY" prompt "$PRIMARY/bin/fm-claude-prompt.sh"
budget 'worker Claude prompt' 6 "$WORKER" prompt "$WORKER/bin/fm-claude-prompt.sh"
budget 'primary Claude host mirror' 70 "$PRIMARY" prompt "$PRIMARY/bin/fm-host-mirror.sh" hook claude
budget 'worker Claude host mirror' 8 "$WORKER" prompt "$WORKER/bin/fm-host-mirror.sh" hook claude
budget 'primary Codex prompt' 42 "$PRIMARY" prompt sh -c "$(codex_command UserPromptSubmit 0 0)"

[ "$FAILED" = 0 ] || exit 1
