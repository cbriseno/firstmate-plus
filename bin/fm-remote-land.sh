#!/usr/bin/env bash
# fm-remote-land.sh [--expect-head <full-reviewed-commit>] <secondmate-id> <task-id>
# Returns a ready Firstmate branch to the primary, through the local merge gate.
# The mirrored child outcome binds the task, branch and head. A scoped return
# survives removal of the live task. An older closed outcome without a scope
# marker requires a reviewed head and the task's canonical fm/<task> branch.
# --tick processes the mirrored ready lines and retries per-route sync.
# A failed landing on a verified route stays a primary obligation until sent.
# --sync [already-syncing-mate] propagates the primary default branch to both
# checkouts of every registered remote route, even without a live endpoint.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
export FM_HOME
REG="$DATA/secondmates.md"

# shellcheck source=bin/fm-local-operation-lib.sh
. "$SCRIPT_DIR/fm-local-operation-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-ff-lib.sh
. "$SCRIPT_DIR/fm-ff-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-remote-ready-lib.sh
. "$SCRIPT_DIR/fm-remote-ready-lib.sh"
# shellcheck source=bin/fm-afk-contract.sh
. "$SCRIPT_DIR/fm-afk-contract.sh"
# shellcheck source=bin/fm-platform-lib.sh
. "$SCRIPT_DIR/fm-platform-lib.sh"
# shellcheck source=bin/fm-obligation-lib.sh
. "$SCRIPT_DIR/fm-obligation-lib.sh"
# shellcheck source=bin/fm-diag.sh
. "$SCRIPT_DIR/fm-diag.sh"

# The watcher surfaces the durable queue on its next poll. This subprocess
# never addresses an endpoint on its own.
watch_event_append() { fm_wake_append "$@"; }
wake() { :; }

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
valid_id() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; }
on() { "$SCRIPT_DIR/fm-on.sh" "$@"; }

verify_return_receipt() (
  local mate=$1 task=$2 branch=$3 head=$4 fingerprint=$5 key=$6 receipt
  receipt=$(mktemp "${TMPDIR:-/tmp}/fm-remote-ready.XXXXXX") || return 1
  trap 'rm -f -- "$receipt"' EXIT
  on "$mate" fm-remote-file.sh get "state/terminal-outcomes/$fingerprint.reported" 65536 > "$receipt" 2>/dev/null || { printf 'error: cannot read remote terminal receipt\n' >&2; return 1; }
  [ "$(fm_meta_get "$receipt" schema)" = fm-terminal-outcome.v1 ] &&
    [ "$(fm_meta_get "$receipt" task_id)" = "$task" ] &&
    [ "$(fm_meta_get "$receipt" state)" = "done" ] &&
    [ "$(fm_meta_get "$receipt" fingerprint)" = "$fingerprint" ] &&
    [ "$(fm_meta_get "$receipt" outcome_key)" = "$key" ] &&
    [ "$(fm_meta_get "$receipt" return_delivery)" = "$branch $head" ] || {
      printf 'error: the announced delivery differs from its terminal receipt\n' >&2
      return 1
    }
)

live_ready() (
  local mate=$1 task=$2 branch=$3 expected=$4 tmp last rc=0
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-remote-land.XXXXXX") || return 1
  trap 'rm -rf -- "$tmp"' EXIT
  on "$mate" fm-remote-file.sh get "state/$task.meta" 65536 --distinguish-absent > "$tmp/meta" 2>/dev/null || rc=$?
  case "$rc" in 0) ;; 3) return 3 ;; *) printf 'error: cannot read remote task metadata\n' >&2; return 1 ;; esac
  [ "$(fm_meta_get "$tmp/meta" kind)" = ship ] &&
    [ "$(fm_meta_get "$tmp/meta" mode)" = local-only ] &&
    [ "$(fm_meta_get "$tmp/meta" project)" = "$SECONDMATE_REGISTRY_HOME" ] || { printf 'error: remote task metadata does not identify a local-only ship for this route\n' >&2; return 1; }
  on "$mate" fm-remote-file.sh get "state/$task.status" 262144 > "$tmp/status" 2>/dev/null || { printf 'error: cannot read remote task status\n' >&2; return 1; }
  last=$(status_current_line "$tmp/status" ship)
  [ "$(status_line_verb "$last")" = "done" ] && [ -z "$(status_own_open_decisions "$tmp/status")" ] || { printf 'error: remote task is not done or has an open decision\n' >&2; return 1; }
  local recorded_branch
  recorded_branch=$(fm_meta_get "$tmp/meta" branch)
  [ "${recorded_branch:-fm/$task}" = "$branch" ] &&
    fm_remote_ready_claim "$(status_line_note "$last")" &&
    [ "$FM_REMOTE_READY_BRANCH" = "$branch" ] &&
    [ "${FM_REMOTE_READY_HEAD:-$expected}" = "$expected" ] || {
      printf 'error: the announced branch differs from the live ready delivery\n' >&2
      return 1
    }
)

load_route() {
  local mate=$1 mode=$2 meta="$STATE/$1.meta"
  valid_id "$mate" || return 1
  secondmate_registry_line_for_id "$REG" "$mate" && [ "$SECONDMATE_REGISTRY_REMOTE" = 1 ] || return 1
  if [ "$mode" = land ] || [ -e "$meta" ] || [ -L "$meta" ]; then
    [ -f "$meta" ] && [ ! -L "$meta" ] &&
      [ "$(fm_meta_get "$meta" kind)" = secondmate ] &&
      [ "$(fm_meta_get "$meta" remote_host)" = "$SECONDMATE_REGISTRY_HOST" ] &&
      [ "$(fm_meta_get "$meta" remote_root)" = "$SECONDMATE_REGISTRY_ROOT" ] &&
      [ "$(fm_meta_get "$meta" home)" = "$SECONDMATE_REGISTRY_HOME" ] || return 1
  fi
  [[ "$SECONDMATE_REGISTRY_HOST" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] &&
    [[ "$SECONDMATE_REGISTRY_ROOT" = /* && "$SECONDMATE_REGISTRY_HOME" = /* ]]
}

# Use the same SSH alias and noninteractive transport constraints as fm-on.
fm_ssh_mux_options
ROUTE_SSH_OPTIONS=(${FM_SSH_MUX_OPTIONS[@]+"${FM_SSH_MUX_OPTIONS[@]}"}
  -o BatchMode=yes -o ForwardAgent=no -o ClearAllForwardings=yes -o 'SendEnv=-*'
  -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=3)
route_git() {
  local ssh_command
  fm_local_operation "$CONFIG" && return 75
  printf -v ssh_command '%q ' "${FM_SSH_BIN:-ssh}" "${ROUTE_SSH_OPTIONS[@]}"
  GIT_SSH_VARIANT=ssh GIT_SSH_COMMAND="$ssh_command" \
    git -C "$FM_ROOT" "$@"
}

fetch_delivery() (
  local mate=$1 branch=$2 expected=$3 ref=$4 candidate="refs/fm/remote-land/$1"
  trap 'git -C "$FM_ROOT" update-ref -d "$candidate"' EXIT
  route_git fetch --quiet --no-tags --no-write-fetch-head "$SECONDMATE_REGISTRY_HOST:$SECONDMATE_REGISTRY_HOME" \
    "+refs/heads/$branch:$candidate" 2>/dev/null || { printf 'error: cannot fetch the remote ready branch\n' >&2; return 1; }
  [ "$(git -C "$FM_ROOT" rev-parse --verify "$candidate^{commit}")" = "$expected" ] ||
    { printf 'error: the fetched branch differs from the announced head\n' >&2; return 1; }
  git -C "$FM_ROOT" update-ref "$ref" "$expected"
)

sync_code_root() {
  local head=$1 root
  fm_local_operation "$CONFIG" && return 75
  # Quote the path for the remote login shell. The only incoming data passed
  # to the fixed script are the configured root and the resolved commit id.
  root=${SECONDMATE_REGISTRY_ROOT//\'/\'\\\'\'}
  "${FM_SSH_BIN:-ssh}" "${ROUTE_SSH_OPTIONS[@]}" -- "$SECONDMATE_REGISTRY_HOST" \
    "bash -s -- '$root' '$head'" <<'SYNC_ROOT'
set -e
FM_ROOT=$1 FM_HOME=$1
# shellcheck disable=SC1091
. "$FM_ROOT/bin/fm-ff-lib.sh"
ff_target "$FM_ROOT" "remote code root" "$2"
[ "$FF_STATUS" = updated ] || [ "$FF_STATUS" = current ]
SYNC_ROOT
}

# Prints the Extensions checkout the remote home names, or "none" when the home
# names none. A missing or unusable checkout is an error.
remote_extensions_source() {
  local home=${SECONDMATE_REGISTRY_HOME//\'/\'\\\'\'}
  "${FM_SSH_BIN:-ssh}" "${ROUTE_SSH_OPTIONS[@]}" -- "$SECONDMATE_REGISTRY_HOST" \
    "bash -s -- '$home'" <<'EXTENSIONS_SOURCE'
set -e
[ -f "$1/config/extensions-source" ] || { printf 'none\n'; exit 0; }
IFS= read -r source < "$1/config/extensions-source"
[ "${source#/}" != "$source" ]
[ "$(git -C "$source" rev-parse --is-inside-work-tree)" = true ]
printf '%s\n' "$source"
EXTENSIONS_SOURCE
}

# The Extensions checkout named by config/extensions-source travels like the
# code root: its head reaches the checkout the remote home names, and that
# home's startup check upgrades its runtime from it. On 9 Dec the remote host ran
# a relay runtime two fixes behind because nothing carried the checkout there.
sync_extensions_source() {
  local mate=$1 source head remote ssh_command receipt="$STATE/.remote-extensions-$1"
  [ -f "$CONFIG/extensions-source" ] && [ ! -L "$receipt" ] || return 0
  IFS= read -r source < "$CONFIG/extensions-source" || return 0
  [[ "$source" = /* ]] || return 0
  head=$(git -C "$source" rev-parse --verify --quiet 'HEAD^{commit}') || return 0
  # A home that names no checkout, or whose checkout refused this head, is
  # asked again after an hour, not every tick.
  if [ -f "$receipt" ]; then
    case "$(< "$receipt")" in
      "$mate:$head") return 0 ;;
      "$mate:$head:none"|"$mate:$head:refused") [ -z "$(find "$receipt" -mmin -60)" ] || return 0 ;;
    esac
  fi
  remote=$(remote_extensions_source) || return 1
  if [ "$remote" = none ]; then printf '%s:%s:none\n' "$mate" "$head" > "$receipt"; return 0; fi
  [[ "$remote" = /* ]] || return 1
  printf -v ssh_command '%q ' "${FM_SSH_BIN:-ssh}" "${ROUTE_SSH_OPTIONS[@]}"
  # The transfer ref only carries the primary's head; the checkout itself moves
  # by fast-forward alone. A rewritten primary history made the plain push fail
  # on every tick from 9 Dec, even with the checkout already at the new head.
  GIT_SSH_VARIANT=ssh GIT_SSH_COMMAND="$ssh_command" git -C "$source" push --quiet \
    "$SECONDMATE_REGISTRY_HOST:$remote" "+$head:refs/fm/primary-extensions" || return 1
  remote=${remote//\'/\'\\\'\'}
  "${FM_SSH_BIN:-ssh}" "${ROUTE_SSH_OPTIONS[@]}" -- "$SECONDMATE_REGISTRY_HOST" \
    "bash -s -- '$remote' '$head'" <<'EXTENSIONS_FF' || { printf '%s:%s:refused\n' "$mate" "$head" > "$receipt"; return 1; }
set -e
git -C "$1" merge --quiet --ff-only "$2"
EXTENSIONS_FF
  printf '%s:%s\n' "$mate" "$head" > "$receipt"
}

sync_route() {
  local mate=$1 head receipt="$STATE/.remote-main-$1"
  sync_extensions_source "$mate" ||
    printf 'warning: the Extensions checkout did not reach remote route %s\n' "$mate" >&2
  head=$(primary_head_commit "$FM_ROOT") || return 1
  [ ! -L "$receipt" ] || return 1
  # Old receipts covered only the home and must not suppress the root update.
  if [ -f "$receipt" ] && [ "$receipt" -nt "$REG" ] && [ "$receipt" -nt "$STATE/$mate.meta" ] &&
    [ "$(< "$receipt")" = "root+home:$head" ]; then
    return 0
  fi
  route_git push --quiet "$SECONDMATE_REGISTRY_HOST:$SECONDMATE_REGISTRY_ROOT" "$head:refs/fm/primary-main" || return 1
  sync_code_root "$head" || return 1
  on "$mate" fm-remote-secondmate-control.sh sync "$mate" "$head" || return 1
  printf 'root+home:%s\n' "$head" > "$receipt"
}

land() {
  local mate=$1 task=$2 branch=$3 expected=$4 scope=$5 receipt=$6 reviewed=$7 key=$8
  local head ref out hold=0 merge_rc=0 live_rc=0 policy
  local review_args=()
  fm_local_operation "$CONFIG" && return 75
  if fm_afk_contract_away_present "$STATE" || { [ -e "$STATE/.afk" ] && [ "$(fm_afk_mode "$STATE")" = away ]; }; then
    printf 'remote local-only landing waits for the captain\n' >&2
    return 75
  fi
  if [ -s "$receipt" ]; then
    head=$(< "$receipt")
    [ "$head" = "$expected" ] || { printf 'error: landing receipt differs from the announced head\n' >&2; return 1; }
    landing_owned=1
  else
    [ ! -e "$STATE/$task.meta" ] && [ ! -L "$STATE/$task.meta" ] ||
      { printf 'error: a local task owns %s\n' "$task" >&2; return 1; }
    if [ -n "$reviewed" ]; then review_args=(--expect-head "$reviewed"); fi
    policy=$("$SCRIPT_DIR/fm-project-mode.sh" firstmate) || return 1
    case "$policy:$reviewed" in
      'local-only on:'*|'local-only off:'?*) ;;
      *) printf 'error: automatic local-only landing is disabled for Firstmate; supply the full reviewed head\n' >&2; return 75 ;;
    esac
    [ "$scope" != none ] || { printf 'error: the remote outcome has no authorized return\n' >&2; return 1; }
    git check-ref-format "refs/heads/$branch" || { printf 'error: invalid remote ready branch\n' >&2; return 1; }
    live_ready "$mate" "$task" "$branch" "$expected" || live_rc=$?
    case "$live_rc" in
      0) ;;
      3)
        if [ -z "$scope" ] && { [ -z "$reviewed" ] || [ "$branch" != "fm/$task" ]; }; then
          printf 'error: a closed legacy delivery requires review of the exact head on fm/%s\n' "$task" >&2
          # Only a reviewed head can land it, so the tick stops asking.
          printf 'closed-legacy\n' > "$receipt"
          return 75
        fi
        ;;
      *) return 1 ;;
    esac
    [ -z "$scope" ] || verify_return_receipt "$mate" "$task" "$branch" "$expected" "$scope" "$key" || return 1
    on "$mate" fm-captain-hold.sh open "$task" --distinguish-absent >/dev/null 2>&1 || hold=$?
    case "$hold" in 0) printf 'remote landing waits for the captain hold\n' >&2; return 75 ;; 1|3) ;; *) printf 'error: cannot check the remote captain hold\n' >&2; return 1 ;; esac
    landing_owned=1
    ref="refs/remotes/$mate/$branch"
    fetch_delivery "$mate" "$branch" "$expected" "$ref" || return 1
    head=$expected
    out=$("$SCRIPT_DIR/fm-merge-local.sh" ${review_args[@]+"${review_args[@]}"} --remote "$task" "$ref" "$head" 2>&1) || merge_rc=$?
    if [ "$merge_rc" -ne 0 ]; then
      printf '%s\n' "$out" >&2
      case "$out" in
        *'conflicts in:'*)
          sync_route "$mate" && "$SCRIPT_DIR/fm-send.sh" "$mate" --fire-and-forget "${head:0:16}" \
            "Integration of $task conflicts with the primary. Rebase its branch on the synchronized default and report a new ready result."
          return $?
          ;;
        *) return "$merge_rc" ;;
      esac
    fi
    printf '%s\n' "$out"
    printf '%s\n' "$head" > "$receipt" || return 1
  fi
  sync_route "$mate" >/dev/null 2>&1 || { printf 'error: cannot synchronize the remote route after landing\n' >&2; return 1; }
  "$SCRIPT_DIR/fm-send.sh" "$mate" --fire-and-forget "${head:0:16}" \
    "The primary integrated $task and synchronized its default branch. Confirm integrated content and close the worker through the normal teardown."
}

route_work() (
  local mode=$1 mate=$2 selected=${3:-} reviewed=${4:-}
  local task line receipt key expected branch scope note claim
  local obligation observed='' old landing_owned landing_rc outcome_lines errors=
  load_route "$mate" "$mode" || { [ "$mode" != land ] || printf 'error: remote route is invalid or does not match its local identity\n' >&2; return 1; }
  local lock="$STATE/.remote-land-$mate.lock"
  fm_lock_try_acquire "$lock" || { [ "$mode" != land ] || printf 'error: remote landing route is busy\n' >&2; return 1; }
  trap 'fm_lock_release "$lock"; [ -z "$errors" ] || rm -f -- "$errors"' EXIT
  if [ -n "$selected" ]; then
    errors=$(mktemp "${TMPDIR:-/tmp}/fm-remote-land-errors.XXXXXX") || { printf 'error: cannot prepare landing diagnostics\n' >&2; return 1; }
  fi
  if fm_local_operation "$CONFIG"; then
    [ "$mode" != land ] || return 75
    return 0
  fi
  case "$mode" in
    --sync) sync_route "$mate" ;;
    --tick|land)
      [ "$mode" != --tick ] || sync_route "$mate" || true
      [ -f "$STATE/$mate.meta" ] || return 0
      [ -f "$STATE/$mate.status" ] && [ ! -L "$STATE/$mate.status" ] || {
        [ -z "$selected" ] || { printf 'error: cannot read the mirrored remote status\n' >&2; return 1; }
        return 0
      }
      local child_line='^(done|failed) \[key=(child-outcome-[A-Za-z0-9._-]+)\]( \[at=[0-9]+\])?: child ([A-Za-z0-9][A-Za-z0-9._-]*) (done|failed): (.*)$'
      local ready_fields='^mode=local-only( yolo=(on|off))? head=([0-9a-f]{40})( return=([0-9a-f]{16}|[0-9a-f]{32}|none))?( report=[^[:space:]]+)*$'
      outcome_lines=$(FM_REMOTE_CHILD_LINE="$child_line" awk '
        $0 ~ ENVIRON["FM_REMOTE_CHILD_LINE"] {
          task=$0; sub(/^[^:]*: child /, "", task); sub(/ .*/, "", task)
          if (!(task in latest)) order[++count]=task
          latest[task]=$0
        }
        END { for (i=1; i<=count; i++) print latest[order[i]] }
      ' "$STATE/$mate.status") || return 1
      local selected_seen=0 primary_head
      primary_head=$(primary_head_commit "$FM_ROOT" 2>/dev/null) || primary_head=
      while IFS= read -r line; do
        [[ "$line" =~ $child_line ]] && [ "${BASH_REMATCH[1]}:${BASH_REMATCH[5]}" = done:done ] || continue
        key=${BASH_REMATCH[2]} task=${BASH_REMATCH[4]} note=${BASH_REMATCH[6]}
        [ -z "$selected" ] || [ "$selected" = "$task" ] || continue
        [[ "${key#child-outcome-"$task"-done-}" =~ ^[0-9a-f]{8}$ ]] || continue
        # The producer appends the fields after the author's complete note.
        claim=${note%% mode=*}
        fm_remote_ready_claim "$claim" && [[ "${note#"$claim "}" =~ $ready_fields ]] || continue
        branch=$FM_REMOTE_READY_BRANCH expected=${BASH_REMATCH[3]} scope=${BASH_REMATCH[5]:-}
        [ "${FM_REMOTE_READY_HEAD:-$expected}" = "$expected" ] || continue
        [ -z "$reviewed" ] || [ "$reviewed" = "$expected" ] ||
          { printf 'error: the announced head differs from the reviewed commit\n' >&2; return 1; }
        selected_seen=1
        receipt="$STATE/.remote-land-$mate-$key"
        obligation="remote-land-$mate-$key"
        if [ -L "$receipt" ]; then
          [ -z "$selected" ] || { printf 'error: landing receipt is a symbolic link\n' >&2; return 1; }
          continue
        fi
        if [ -f "$receipt" ] && [ "$(< "$receipt")" = sent ]; then
          fm_obligation_clear "$obligation" || return 1
          [ -z "$selected" ] || return 0
          continue
        fi
        # Each tick re-read the remote records of every unreceipted delivery
        # over ssh: 14 November deliveries, most of them already on main, kept
        # the remote-reply long poll from ever finishing its window (11 Dec).
        if [ -f "$receipt" ] && [ "$(< "$receipt")" = closed-legacy ]; then
          [ -n "$selected" ] || continue
          rm -f -- "$receipt"
        fi
        if [ -z "$selected" ] && [ -z "$scope" ] && [ ! -s "$receipt" ] && [ -n "$primary_head" ] &&
          git -C "$FM_ROOT" merge-base --is-ancestor "$expected" "$primary_head" 2>/dev/null; then
          # A legacy delivery the primary already contains landed another way;
          # its worker is long gone, so nothing is left to confirm.
          printf 'sent\n' > "$receipt" || return 1
          fm_obligation_clear "$obligation" || return 1
          continue
        fi
        landing_owned=0; landing_rc=0
        if [ -n "$selected" ]; then
          land "$mate" "$task" "$branch" "$expected" "$scope" "$receipt" "$reviewed" "$key" 2>"$errors" || landing_rc=$?
          if [ -s "$errors" ]; then cat "$errors" >&2
          elif [ "$landing_rc" -ne 0 ]; then printf 'error: remote landing failed (status %s)\n' "$landing_rc" >&2
          fi
        else
          land "$mate" "$task" "$branch" "$expected" "$scope" "$receipt" "$reviewed" "$key" || landing_rc=$?
        fi
        if [ "$landing_rc" -eq 0 ]; then
          printf 'sent\n' > "$receipt" || return 1
          fm_obligation_clear "$obligation" || return 1
          [ -z "$selected" ] || return 0
        elif [ "$landing_owned" -eq 1 ] && [ "$landing_rc" -ne 75 ]; then
          observed="$observed $obligation "
          fm_obligation_observe "$obligation" result "$key" \
            "remote result $task from $mate did not finish landing; run fm-remote-land.sh $mate $task to inspect the retry" "" "$mate" || return 1
        else
          fm_obligation_clear "$obligation" || return 1
        fi
        if [ -n "$selected" ]; then return 1; fi
      done <<< "$outcome_lines"
      if [ -z "$selected" ]; then
        for old in "$STATE"/.obligation-remote-land-"$mate"-child-outcome-*; do
          [ -f "$old" ] || continue
          key=${old##*/.obligation-}
          [[ "$observed" = *" $key "* ]] || fm_obligation_clear "$key" || return 1
        done
      fi
      if [ -n "$selected" ] && [ "$selected_seen" -eq 0 ]; then
        printf 'error: no ready result for the selected remote task\n' >&2
      fi
      [ -z "$selected" ] ;;
  esac
)

reviewed_head=
if [ "${1:-}" = --expect-head ]; then
  [ "$#" -eq 4 ] && [[ "$2" =~ ^[0-9a-f]{40}$ ]] || exit 2
  reviewed_head=$2
  shift 2
fi
case "${1:-}" in
  --sync|--tick)
    [ -z "$reviewed_head" ] || exit 2
    [ "$#" -eq 1 ] || { [ "$1" = --sync ] && [ "$#" -eq 2 ] && valid_id "$2"; } || exit 2
    fm_local_operation "$CONFIG" && exit 0
    [ -f "$REG" ] && [ ! -e "$FM_HOME/.fm-secondmate-home" ] || exit 0
    route_pids=()
    while IFS= read -r line || [ -n "$line" ]; do
      secondmate_registry_parse_line "$line" && [ "$SECONDMATE_REGISTRY_REMOTE" = 1 ] || continue
      mate=$SECONDMATE_REGISTRY_ID
      [ "$mate" != "${2:-}" ] || continue
      route_work "$1" "$mate" &
      route_pids+=("$!")
    done < "$REG"
    rc=0
    for pid in ${route_pids[@]+"${route_pids[@]}"}; do
      wait "$pid" || rc=1
    done
    exit "$rc"
    ;;
  *)
    if [ "$#" -ne 2 ] || ! valid_id "$2"; then
      printf 'error: expected a remote route and a valid task id\n' >&2
      exit 2
    fi
    if fm_local_operation "$CONFIG"; then
      printf 'remote landing deferred by %s/local-operation\n' "$CONFIG" >&2
      exit 75
    fi
    [ ! -e "$FM_HOME/.fm-secondmate-home" ] || die "only the primary can integrate remote work"
    route_work land "$@" "$reviewed_head"
    ;;
esac
