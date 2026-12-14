#!/usr/bin/env bash
# Host-local lifecycle control for the remote secondmate home selected by fm-on.
#
# Usage:
#   fm-remote-secondmate-control.sh launch <id> <harness> <model|-> <effort|-> herdr [traceparent]
#   fm-remote-secondmate-control.sh relaunch <id> <harness> <model|default|-> <effort|default|->
#   fm-remote-secondmate-control.sh state <id> [--with-route]
#   fm-remote-secondmate-control.sh route <id>
#   fm-remote-secondmate-control.sh send <id> <message> [fire-and-forget]
#   fm-remote-secondmate-control.sh key <id> <key>
#   fm-remote-secondmate-control.sh capture <id> [lines]
#   fm-remote-secondmate-control.sh observe <id>
#   fm-remote-secondmate-control.sh sync <id> [<parent-commit>]
#   fm-remote-secondmate-control.sh update <id>
#   fm-remote-secondmate-control.sh retire <id> [--force]
#
# Remote placement ends here, but the second-mate agent always runs on the
# Herdr backend in the dedicated fm-remote session, so launch refuses any other
# selection rather than reading this home's config/backend. The interactive
# default session remains for the user's work.
# fm-spawn/fm-send/fm-teardown keep owning the local endpoint mechanics.
# The home's own workers keep their ordinary backend selection.
# bin/fm-remote-doctor.sh owns that host's readiness for Herdr.
# docs/remote-secondmates.md owns why.
#
# With <parent-commit>, sync follows the PARENT PRIMARY's default-branch commit,
# which the parent resolves on its own checkout and passes in, so a remote home
# tracks the primary exactly like a local one instead of stopping at whatever
# this host's Firstmate copy happens to hold. Omitting <parent-commit> targets
# this host's own code-root HEAD instead, which is what /updatefirstmate wants
# after it has refreshed that
# code root from origin. Because this home is a standalone clone, the target
# commit is imported here first and the fast-forward itself is the shared one in
# bin/fm-ff-lib.sh, so the clean, ancestry, and branch guards have a single owner.
# A private parent-route state directory stores only the remote secondmate
# agent's endpoint record; the home's own
# state/*.meta remains reserved for workers the secondmate supervises.
# A voluntary relay changes the home lock's owner without running fm-spawn.
# Resolve that owner before treating the recorded pane as absent. A
# --with-route probe also reconciles the host record and returns the route
# to the parent with the state verdict on the final line.
# Retirement closes only this secondmate's panes or workspace and never
# stops fm-remote or removes a sibling secondmate's workspace or panes.
#
# Relaunch is not a second lifecycle implementation: it runs the ORDINARY local
# control plane here, because from this host the mate is a plain local
# secondmate. cmd_relaunch below owns why the parent must hand it the profile.
# It ends by printing the same route block `route` prints, so a caller that
# invoked it directly (rather than through bin/fm-remote-secondmate-relaunch.sh,
# which reads this block to keep the parent's own record in sync) still gets
# the confirmed identity.
#
# The optional launch traceparent is the per-task W3C trace-context carrier the
# PARENT home resolved for this secondmate; this host only delivers it to the
# pane, and fm-spawn validates it (bin/fm-trace-context-lib.sh). Omitting it is
# the default-off path. print_route echoes the carrier the endpoint actually
# holds, including for an already-alive endpoint that was not relaunched, so the
# parent records the identity the agent really received rather than an intent.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONTROL_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
TARGET_HOME=${FM_HOME:?FM_HOME is required}
CONTROL_STATE="$TARGET_HOME/state/parent-route"
CONTROL_DATA="$TARGET_HOME/data/.parent-route"
REMOTE_HERDR_SESSION=fm-remote

die() { printf 'error: %s\n' "$1" >&2; exit 1; }
usage() { sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
validate_id() { case "$1" in ''|*[!A-Za-z0-9._-]*) die "invalid secondmate id: $1" ;; esac; }

# Sourcing fm-wake-lib.sh through the libraries below creates "$FM_HOME/state",
# so recognize an already-retired home before loading them rather than
# fabricating an unseeded home that every later retirement then refuses.
# The accepted arguments match the retire dispatcher's.
if [ "${1:-}" = retire ] && [ ! -e "$TARGET_HOME" ] && [ ! -L "$TARGET_HOME" ]; then
  case "$#:${3:-}" in
    2:|3:|3:--force) validate_id "$2"; printf 'already-retired: %s\n' "$2"; exit 0 ;;
    *) usage ;;
  esac
fi

# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-ff-lib.sh
. "$SCRIPT_DIR/fm-ff-lib.sh"
# shellcheck source=bin/fm-pending-reply-lib.sh
. "$SCRIPT_DIR/fm-pending-reply-lib.sh"
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$SCRIPT_DIR/fm-task-inbox-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-remote-secondmate-route-lib.sh
. "$SCRIPT_DIR/fm-remote-secondmate-route-lib.sh"

validate_home() { # <id>
  local id=$1 marker
  [ -d "$TARGET_HOME" ] && [ ! -L "$TARGET_HOME" ] || die "remote secondmate home is unavailable or unsafe"
  [ -f "$TARGET_HOME/.fm-secondmate-home" ] && [ ! -L "$TARGET_HOME/.fm-secondmate-home" ] \
    || die "remote home is not a seeded secondmate home"
  marker=$(cat "$TARGET_HOME/.fm-secondmate-home")
  [ "$marker" = "$id" ] || die "remote home belongs to $marker, not $id"
  [ -f "$TARGET_HOME/AGENTS.md" ] && [ -d "$TARGET_HOME/bin" ] || die "remote home is not a Firstmate checkout"
}

meta_path() { printf '%s/%s.meta\n' "$CONTROL_STATE" "$1"; }

remote_endpoint_load() {
  local id=$1 herdr_session
  REMOTE_ENDPOINT_ERROR=
  REMOTE_ENDPOINT_META=$(meta_path "$id")
  if ! fm_backend_validate_task_endpoint "$REMOTE_ENDPOINT_META" "$id" 2>/dev/null; then
    REMOTE_ENDPOINT_ERROR="remote secondmate $id endpoint metadata is invalid; refusing access until it is explicitly migrated"
    return 1
  fi
  REMOTE_ENDPOINT_BACKEND=$FM_BACKEND_VALIDATED_BACKEND
  REMOTE_ENDPOINT_TARGET=$FM_BACKEND_VALIDATED_TARGET
  if [ "$REMOTE_ENDPOINT_BACKEND" != herdr ]; then
    REMOTE_ENDPOINT_ERROR="remote secondmate $id endpoint is recorded on backend '$REMOTE_ENDPOINT_BACKEND', expected 'herdr'; refusing access until it is explicitly migrated"
    return 1
  fi
  herdr_session=$(fm_backend_meta_exact_value "$REMOTE_ENDPOINT_META" herdr_session 2>/dev/null || true)
  if [ "$herdr_session" != "$REMOTE_HERDR_SESSION" ]; then
    REMOTE_ENDPOINT_ERROR="remote secondmate $id endpoint is recorded in Herdr session '${herdr_session:-missing}', expected '$REMOTE_HERDR_SESSION'; refusing access until it is explicitly migrated"
    return 1
  fi
  case "$REMOTE_ENDPOINT_TARGET" in
    "$REMOTE_HERDR_SESSION":?*) ;;
    *)
      REMOTE_ENDPOINT_ERROR="remote secondmate $id endpoint target '$REMOTE_ENDPOINT_TARGET' is outside Herdr session '$REMOTE_HERDR_SESSION'; refusing access until it is explicitly migrated"
      return 1
      ;;
  esac
}

remote_endpoint_require() {
  remote_endpoint_load "$1" || die "$REMOTE_ENDPOINT_ERROR"
}

# Bind the seeded home to the exact pane whose shell owns its live lock PID.
# A live but unlocatable owner vetoes both recovery and terminal input.
remote_endpoint_sample() {
  local lock_state lock_pid located
  REMOTE_ENDPOINT_STATE=unverified
  REMOTE_ENDPOINT_OWNER=
  REMOTE_ENDPOINT_OWNER_IDENTITY=
  REMOTE_ENDPOINT_CURRENT=
  fm_session_lock_inspect "$TARGET_HOME/state"
  lock_state=$FM_LOCK_INSPECT_STATE
  lock_pid=$FM_LOCK_INSPECT_PID
  case "$lock_state" in
    held)
      [ "$(fm_backend_meta_exact_value "$REMOTE_ENDPOINT_META" worktree)" = "$TARGET_HOME" ] || return 0
      REMOTE_ENDPOINT_OWNER_IDENTITY=$(fm_session_lock_retirement_identity "$lock_pid") || return 0
      located=$(FM_STATE_OVERRIDE="$TARGET_HOME/state" FM_BACKEND=herdr HERDR_SESSION="$REMOTE_HERDR_SESSION" \
        "$SCRIPT_DIR/fm-overseer-primary.sh" --locate "$lock_pid" 2>/dev/null) || return 0
      case "$located" in "herdr $REMOTE_HERDR_SESSION":?*) ;; *) return 0 ;; esac
      fm_session_lock_inspect "$TARGET_HOME/state"
      [ "$FM_LOCK_INSPECT_STATE" = held ] && [ "$FM_LOCK_INSPECT_PID" = "$lock_pid" ] &&
        [ "$(fm_session_lock_retirement_identity "$lock_pid")" = "$REMOTE_ENDPOINT_OWNER_IDENTITY" ] || return 0
      REMOTE_ENDPOINT_OWNER=$lock_pid
      REMOTE_ENDPOINT_CURRENT=${located#herdr }
      REMOTE_ENDPOINT_STATE=alive
      ;;
    free|stale)
      REMOTE_ENDPOINT_STATE=$(fm_backend_agent_state "$REMOTE_ENDPOINT_BACKEND" "$REMOTE_ENDPOINT_TARGET" 2>/dev/null) ||
        REMOTE_ENDPOINT_STATE=unreadable
      # A lock claim or owner change during the backend probe is in flight.
      fm_session_lock_inspect "$TARGET_HOME/state"
      if [ "$FM_LOCK_INSPECT_STATE" != "$lock_state" ] || [ "$FM_LOCK_INSPECT_PID" != "$lock_pid" ] ||
        remote_endpoint_owner_in_transition; then
        REMOTE_ENDPOINT_STATE=unverified
      fi
      ;;
  esac
}

remote_endpoint_owner_in_transition() {
  local state="$TARGET_HOME/state"
  [ -e "$state/.lock.acquire" ] || [ -L "$state/.lock.acquire" ] || fm_session_lock_live_successor "$state"
}

remote_endpoint_publish_owner() (
  local target=$REMOTE_ENDPOINT_CURRENT pane info placement workspace tab claim="$TARGET_HOME/state/.lock.acquire"
  pane=${target#"$REMOTE_HERDR_SESSION:"}
  fm_backend_endpoint_atom_valid "${pane//:/_}" || return 1
  info=$(fm_backend_herdr_cli "$REMOTE_HERDR_SESSION" pane get "$pane" 2>/dev/null) || return 1
  placement=$(jq -er --arg pane "$pane" '
      .result.pane | select(.pane_id == $pane)
      | [.workspace_id,.tab_id] | select(all(.[]; type == "string" and length > 0)) | @tsv
    ' <<< "$info") || return 1
  IFS=$'\t' read -r workspace tab <<< "$placement"
  fm_backend_endpoint_atom_valid "$workspace" && fm_backend_endpoint_atom_valid "${tab//:/_}" || return 1
  fm_lock_try_acquire "$claim" || return 1
  trap 'fm_lock_release "$claim"' EXIT
  fm_session_lock_inspect "$TARGET_HOME/state"
  [ "$FM_LOCK_INSPECT_STATE" = held ] && [ "$FM_LOCK_INSPECT_PID" = "$REMOTE_ENDPOINT_OWNER" ] &&
    [ "$(fm_session_lock_retirement_identity "$REMOTE_ENDPOINT_OWNER")" = "$REMOTE_ENDPOINT_OWNER_IDENTITY" ] || return 1
  fm_remote_secondmate_route_update "$REMOTE_ENDPOINT_META" "window=$target" \
    "herdr_pane_id=$pane" "herdr_workspace_id=$workspace" "herdr_tab_id=$tab"
)

# Run under the route metadata lock. The stable parent inbox is outside the
# endpoint record, so recovery never moves or republishes its messages.
remote_endpoint_refresh() {  # <id>
  remote_endpoint_sample
  [ -n "$REMOTE_ENDPOINT_CURRENT" ] && [ "$REMOTE_ENDPOINT_CURRENT" != "$REMOTE_ENDPOINT_TARGET" ] || return 0
  if remote_inbox_owe_ring "$1" && fm_backend_source herdr && remote_endpoint_publish_owner; then
    REMOTE_ENDPOINT_TARGET=$REMOTE_ENDPOINT_CURRENT
  else
    REMOTE_ENDPOINT_STATE=unverified
  fi
}

remote_endpoint_require_current() { # <id>
  local meta_lock
  meta_lock=$(fm_meta_lock_path "$(meta_path "$1")") || die "invalid endpoint metadata lock"
  fm_task_inbox_lock_acquire "$meta_lock" || die "endpoint metadata is busy; retry"
  if ! remote_endpoint_load "$1"; then
    fm_lock_release "$meta_lock"
    die "$REMOTE_ENDPOINT_ERROR"
  fi
  remote_endpoint_refresh "$1"
  fm_lock_release "$meta_lock"
  case "$REMOTE_ENDPOINT_STATE" in
    alive|dead|missing) ;;
    *) die "remote endpoint owner is $REMOTE_ENDPOINT_STATE; retry after it can be verified" ;;
  esac
}

# Publish the obligation before enqueuing or changing the route. It lives in
# the stable inbox, so it also survives a cut, a deferred send to the same
# panel, or replacement of the endpoint metadata. The metadata lock serializes
# publication with a confirmed ring, which announces the whole inbox.
remote_inbox_owe_ring() {  # <id>
  local inbox marker
  inbox=$(fm_task_inbox_dir "$CONTROL_STATE" "$1")
  marker="$inbox/.doorbell-pending"
  [ ! -L "$inbox" ] && [ ! -L "$marker" ] || return 1
  [ -d "$marker" ] || { mkdir -p "$inbox" && mkdir "$marker"; }
}

# Older controllers could leave an unhandled record without an obligation.
# Adopt the inbox once, under the metadata lock, by recording the obligation
# before recording adoption. A cut between those writes can safely retry.
remote_inbox_adopt() {  # <id> <inbox>
  local inbox=$2 adopted="$2/.doorbell-tracked"
  [ ! -L "$inbox" ] && [ ! -L "$adopted" ] || return 1
  [ -d "$adopted" ] || { remote_inbox_owe_ring "$1" && mkdir "$adopted"; }
}

remote_inbox_ring_owed() {  # <id>, with the metadata lock held
  local record inbox marker
  inbox=$(fm_task_inbox_dir "$CONTROL_STATE" "$1")
  [ -e "$inbox" ] || [ -L "$inbox" ] || return 0
  remote_inbox_adopt "$1" "$inbox" || return 1
  marker="$inbox/.doorbell-pending"
  [ -d "$marker" ] && [ ! -L "$marker" ] || return 0
  for record in "$inbox"/*.msg; do
    [ -f "$record" ] && [ ! -L "$record" ] || continue
    remote_endpoint_ring "$1" "$record" || return 0
    break
  done
  rmdir -- "$marker"
}

remote_endpoint_ring() {  # <id> <record>
  if [ -n "$REMOTE_ENDPOINT_OWNER" ]; then
    [ "$(cat "$TARGET_HOME/state/.lock" 2>/dev/null)" = "$REMOTE_ENDPOINT_OWNER" ] &&
      [ "$(fm_session_lock_retirement_identity "$REMOTE_ENDPOINT_OWNER")" = "$REMOTE_ENDPOINT_OWNER_IDENTITY" ] || return 3
  fi
  [ -f "$2" ] || return 3
  fm_task_inbox_ring herdr "$REMOTE_ENDPOINT_TARGET" "$2" "fm-$1"
}

state_value() ( # <id> [--with-route]; prints recovery-grade state last
  local id=$1 route=${2:-} meta meta_lock
  meta=$(meta_path "$id")
  if [ ! -e "$meta" ] && [ ! -L "$meta" ]; then
    fm_session_lock_inspect "$TARGET_HOME/state"
    case "$FM_LOCK_INSPECT_STATE" in
      free|stale)
        if remote_endpoint_owner_in_transition; then printf 'unverified\n'; else printf 'missing\n'; fi
        ;;
      *) printf 'unverified\n' ;;
    esac
    return 0
  fi
  if [ -n "$route" ]; then
    meta_lock=$(fm_meta_lock_path "$meta") || return 1
    fm_task_inbox_lock_acquire "$meta_lock" || { printf 'unverified\n'; return 0; }
    trap 'fm_lock_release "$meta_lock"' EXIT
  fi
  if ! remote_endpoint_load "$id"; then
    printf 'error: %s\n' "$REMOTE_ENDPOINT_ERROR" >&2
    printf 'unverified\n'
    return 0
  fi
  if [ -z "$route" ]; then
    remote_endpoint_sample
  else
    remote_endpoint_refresh "$id"
    if [ "$REMOTE_ENDPOINT_STATE" = alive ]; then
      remote_inbox_ring_owed "$id" || true
      print_route "$id"
    fi
  fi
  printf '%s\n' "$REMOTE_ENDPOINT_STATE"
)

print_route() { # <id>
  local id=$1 harness model effort traceparent
  remote_endpoint_require "$id"
  harness=$(fm_meta_get "$REMOTE_ENDPOINT_META" harness)
  model=$(fm_meta_get "$REMOTE_ENDPOINT_META" model)
  effort=$(fm_meta_get "$REMOTE_ENDPOINT_META" effort)
  traceparent=$(fm_meta_get "$REMOTE_ENDPOINT_META" traceparent)
  printf 'schema=fm-remote-secondmate-control.v1\n'
  printf 'backend=%s\n' "$REMOTE_ENDPOINT_BACKEND"
  printf 'target=%s\n' "$REMOTE_ENDPOINT_TARGET"
  printf 'herdr_session=%s\n' "$REMOTE_HERDR_SESSION"
  printf 'harness=%s\n' "$harness"
  printf 'model=%s\n' "$model"
  printf 'effort=%s\n' "$effort"
  [ -z "$traceparent" ] || printf 'traceparent=%s\n' "$traceparent"
}

cmd_route() {
  local id=$1 meta
  validate_id "$id"
  validate_home "$id"
  meta=$(meta_path "$id")
  if [ ! -f "$meta" ] || [ -L "$meta" ]; then
    die "remote secondmate has no endpoint metadata"
  fi
  print_route "$id"
}

cmd_launch() {
  local id=$1 harness=$2 model=$3 effort=$4 selected_backend=$5 traceparent=${6:-}
  local current meta out herdr_session

  validate_id "$id"
  validate_home "$id"
  case "$harness" in
    claude|codex) ;;
    *) die "unverified remote secondmate harness: $harness" ;;
  esac
  case "$effort" in -|low|medium|high|xhigh|max|ultra) ;; *) die "invalid remote secondmate effort: $effort" ;; esac
  if [ "$effort" = ultra ]; then
    "$SCRIPT_DIR/fm-harness.sh" validate-native-effort "$harness" "$model" "$effort" || return 1
  fi
  # Herdr is required on this host, not merely preferred: its server belongs to
  # the GUI login session, so the endpoint survives every SSH disconnection that
  # a remote route depends on. bin/fm-remote-doctor.sh is the readiness owner.
  case "$selected_backend" in herdr) ;; *) die "a remote secondmate runs only on the herdr backend, not '$selected_backend'" ;; esac
  mkdir -p "$CONTROL_STATE" "$CONTROL_DATA"
  meta=$(meta_path "$id")
  if [ -f "$meta" ]; then
    remote_endpoint_require "$id"
    remote_endpoint_sample
    current=$REMOTE_ENDPOINT_STATE
    case "$current" in
      alive)
        # An already live peer may be a successor to the recorded pane.
        out=$(state_value "$id" --with-route)
        [ "${out##*$'\n'}" = alive ] || die "remote endpoint route changed during launch; retry"
        printf '%s\n' "${out%$'\n'alive}"
        return 0
        ;;
      dead)
        fm_backend_kill "$REMOTE_ENDPOINT_BACKEND" "$REMOTE_ENDPOINT_TARGET" 2>/dev/null \
          || die "could not remove the confirmed agent-less endpoint"
        ;;
      missing) ;;
      *) die "remote endpoint state is $current; refusing duplicate launch" ;;
    esac
  else
    fm_session_lock_inspect "$TARGET_HOME/state"
    case "$FM_LOCK_INSPECT_STATE" in
      free|stale)
        if remote_endpoint_owner_in_transition; then
          die "remote home is handing off its primary lock; refusing duplicate launch"
        fi
        ;;
      *) die "remote home has a possible primary owner without route metadata; refusing duplicate launch" ;;
    esac
  fi
  # The parent owns both convergence legs before it asks for this launch: it
  # already fast-forwarded this home to ITS primary commit and pushed inherited
  # local material, so this spawn must not redo either against this host's own
  # Firstmate copy, which would target the wrong checkout.
  ARGS=("$id" "$TARGET_HOME" --secondmate --harness "$harness" --backend "$selected_backend")
  [ "$model" = - ] || ARGS+=(--model "$model")
  [ "$effort" = - ] || ARGS+=(--effort "$effort")
  [ -z "$traceparent" ] || ARGS+=(--traceparent "$traceparent")
  if ! out=$(HERDR_SESSION="$REMOTE_HERDR_SESSION" FM_HOME="$CONTROL_ROOT" FM_ROOT_OVERRIDE="$CONTROL_ROOT" \
    FM_STATE_OVERRIDE="$CONTROL_STATE" FM_DATA_OVERRIDE="$CONTROL_DATA" \
    FM_CONFIG_OVERRIDE="$TARGET_HOME/config" FM_SKIP_SECONDMATE_INHERIT=1 \
    FM_SKIP_SECONDMATE_SYNC=1 \
    "$SCRIPT_DIR/fm-spawn.sh" "${ARGS[@]}" 2>&1); then
    [ -z "$out" ] || printf '%s\n' "$out" >&2
    die "remote host-local secondmate launch failed"
  fi
  [ -f "$meta" ] || die "remote launch returned without endpoint metadata"
  herdr_session=$(fm_meta_get "$meta" herdr_session)
  [ "$herdr_session" = "$REMOTE_HERDR_SESSION" ] \
    || die "remote launch recorded Herdr session '${herdr_session:-missing}', expected '$REMOTE_HERDR_SESSION'"
  print_route "$id"
}

# Restart the second-mate agent this host runs, by executing the ORDINARY local
# control plane here. From this host's point of view the mate is a plain local
# secondmate: its endpoint record under the private parent-route state directory
# was written by a host-local fm-spawn and carries no remote_host= field, so
# bin/fm-control.sh's remote refusal never fires, and every checkpoint, journal,
# rollback, and postcondition that plane owns applies unchanged. This verb is the
# transport hop, not a second implementation.
#
# harness/model/effort come from the PARENT and are passed explicitly, because
# config/secondmate-harness is deliberately not inherited into a secondmate home:
# the copy on this host is a different home's file, so letting the control plane
# re-resolve it here would silently drift the mate onto another runtime. `default`
# explicitly clears an absent parent pin; `-` remains its compatibility spelling.
cmd_relaunch() {
  local id=$1 harness=$2 model=$3 effort=$4
  local -a control_args

  validate_id "$id"
  validate_home "$id"
  case "$harness" in
    claude|codex) ;;
    *) die "unverified remote secondmate harness: $harness" ;;
  esac
  case "$effort" in -|default|low|medium|high|xhigh|max|ultra) ;; *) die "invalid remote secondmate effort: $effort" ;; esac
  case "$model" in *[[:space:]]*) die "invalid remote secondmate model: $model" ;; esac
  if [ "$effort" = ultra ]; then
    "$SCRIPT_DIR/fm-harness.sh" validate-native-effort "$harness" "$model" "$effort" || return 1
  fi
  remote_endpoint_require_current "$id"
  [ "$model" != - ] || model=default
  [ "$effort" != - ] || effort=default
  control_args=("$id" relaunch --harness "$harness" --model "$model" --effort "$effort")
  # The same launch-boundary facts cmd_launch establishes: the endpoint lives in
  # the dedicated fm-remote session, and the parent already owns both convergence
  # legs, so the host-local spawn must not re-sync or re-inherit against this
  # host's own Firstmate copy.
  HERDR_SESSION="$REMOTE_HERDR_SESSION" FM_HOME="$CONTROL_ROOT" FM_ROOT_OVERRIDE="$CONTROL_ROOT" \
    FM_STATE_OVERRIDE="$CONTROL_STATE" FM_DATA_OVERRIDE="$CONTROL_DATA" \
    FM_CONFIG_OVERRIDE="$TARGET_HOME/config" FM_SKIP_SECONDMATE_INHERIT=1 \
    FM_SKIP_SECONDMATE_SYNC=1 \
    "$SCRIPT_DIR/fm-control.sh" "${control_args[@]}"
  # A parent tracking this route needs the identity the relaunch actually
  # produced, not the one it asked for, so it can republish its own record the
  # same way cmd_launch's caller already does. Reading it back from the
  # endpoint's own republished metadata - rather than trusting these argv
  # values - is what makes that record correct even when relaunch resolved
  # "default" against a configured pin this call never saw.
  print_route "$id"
}

cmd_send() (
  local id=$1 message=$2 delivery_mode=${3:-} rec ring_rc=0 meta meta_lock inbox marker already_owed=0
  validate_id "$id"
  [ -z "$delivery_mode" ] || [ "$delivery_mode" = fire-and-forget ] || die "invalid send delivery mode"
  validate_home "$id"
  meta=$(meta_path "$id")
  meta_lock=$(fm_meta_lock_path "$meta") || die "remote secondmate metadata lock path is invalid"
  fm_task_inbox_lock_acquire "$meta_lock" \
    || die "remote secondmate endpoint metadata could not be locked for final delivery validation"
  trap 'fm_lock_release "$meta_lock"' EXIT
  remote_endpoint_require "$id"
  # A remote steer is delivered by durable record, never by typing its payload
  # into the pane: write it into this secondmate's host-local steering inbox,
  # then ring the constant self-describing doorbell into the recorded pane,
  # best-effort (bin/fm-task-inbox-lib.sh owns the record and doorbell). The
  # write is idempotent - re-running the same request after an ambiguous
  # transport failure lands on the existing record instead of a duplicate - so
  # the parent may safely repeat this leg. Exit 0 once the record durably
  # exists; an unconfirmed doorbell remains owed to the whole remote inbox.
  inbox=$(fm_task_inbox_dir "$CONTROL_STATE" "$id")
  remote_inbox_adopt "$id" "$inbox" || die "steering-inbox doorbell tracking could not be initialized"
  marker="$inbox/.doorbell-pending"
  [ ! -d "$marker" ] || already_owed=1
  remote_inbox_owe_ring "$id" || die "steering-inbox doorbell obligation could not be recorded"
  if ! rec=$(fm_task_inbox_write_idempotent "$CONTROL_STATE" "$id" "$message" "$delivery_mode"); then
    die "steering-inbox record could not be written under $CONTROL_STATE/$id.inbox"
  fi
  printf "sent %s %s\n" "$id" "${rec##*/}"
  case "$rec" in
    */handled/*)
      # The dedup landed on a record the worker already acknowledged: the
      # steer was delivered and acted on, so there is nothing to announce.
      printf 'notice: this steer was already delivered and acknowledged at %s; nothing re-rung\n' "$rec" >&2
      [ "$already_owed" = 1 ] || rmdir -- "$marker" || true
      return 0
      ;;
  esac
  remote_endpoint_refresh "$id"
  if [ "$REMOTE_ENDPOINT_STATE" != alive ]; then
    printf 'notice: doorbell deferred while the primary endpoint is %s; the steer is durably recorded at %s\n' \
      "$REMOTE_ENDPOINT_STATE" "$rec" >&2
    return 0
  fi
  remote_endpoint_ring "$id" "$rec" || ring_rc=$?
  case "$ring_rc" in
    0) rmdir -- "$marker" || true ;;
    1) printf 'notice: doorbell skipped (composer visibly holds pending text); the steer is durably recorded at %s\n' "$rec" >&2 ;;
    2) printf 'notice: doorbell submission unconfirmed at %s; the steer is durably recorded at %s\n' "$REMOTE_ENDPOINT_TARGET" "$rec" >&2 ;;
    3) printf 'notice: doorbell not typed because the agent in %s has exited; the steer is durably recorded at %s for recovery\n' "$REMOTE_ENDPOINT_TARGET" "$rec" >&2 ;;
  esac
)

cmd_key() {
  local id=$1 key=$2
  validate_id "$id"
  validate_home "$id"
  remote_endpoint_require_current "$id"
  FM_HOME="$TARGET_HOME" FM_ROOT_OVERRIDE="$CONTROL_ROOT" FM_STATE_OVERRIDE="$TARGET_HOME/state" \
    "$SCRIPT_DIR/fm-send.sh" "$REMOTE_ENDPOINT_TARGET" --key "$key"
}

cmd_capture() {
  local id=$1 lines=${2:-20}
  validate_id "$id"
  validate_home "$id"
  case "$lines" in ''|*[!0-9]*|0) die "capture line count must be positive" ;; esac
  [ "$lines" -le 100 ] || die "capture line count exceeds 100"
  remote_endpoint_require_current "$id"
  fm_backend_capture "$REMOTE_ENDPOINT_BACKEND" "$REMOTE_ENDPOINT_TARGET" "$lines" "fm-$id" | head -c 65536
}

cmd_observe() {
  local id=$1 harness
  validate_id "$id"
  validate_home "$id"
  remote_endpoint_require_current "$id"
  harness=$(fm_meta_get "$REMOTE_ENDPOINT_META" harness)
  fm_pending_reply_backend_observation "$REMOTE_ENDPOINT_BACKEND" "$REMOTE_ENDPOINT_TARGET" "fm-$id" "$harness"
  printf '\n'
}

# Make <commit> readable in this home's own object store without moving any other
# checkout. Ordered by cost: already present, then this host's Firstmate copy (a
# read-only fetch of that one commit, which never advances that copy's HEAD), then
# the home's own origin for that one commit. No pack transport beyond those two.
import_home_commit() { # <home> <commit>
  local home=$1 commit=$2
  if git -C "$home" cat-file -e "$commit^{commit}" 2>/dev/null; then return 0; fi
  if git -C "$home" fetch --quiet --no-tags -- "$CONTROL_ROOT" "$commit" 2>/dev/null \
    && git -C "$home" cat-file -e "$commit^{commit}" 2>/dev/null; then
    return 0
  fi
  if git -C "$home" remote get-url origin >/dev/null 2>&1 \
    && git -C "$home" fetch --quiet --no-tags -- origin "$commit" 2>/dev/null \
    && git -C "$home" cat-file -e "$commit^{commit}" 2>/dev/null; then
    return 0
  fi
  return 1
}

cmd_sync() {
  local id=$1 commit report out
  validate_id "$id"
  validate_home "$id"
  if [ "$#" -ge 2 ]; then
    commit=$2
    case "$commit" in *[!0-9a-f]*) die "sync target must be a full 40-character commit id" ;; esac
    [ "${#commit}" -eq 40 ] || die "sync target must be a full 40-character commit id"
  else
    commit=$(git -C "$CONTROL_ROOT" rev-parse HEAD 2>/dev/null) || die "remote code root HEAD is unreadable"
  fi
  import_home_commit "$TARGET_HOME" "$commit" \
    || die "remote home could not import $commit from this host's Firstmate copy or the home's origin; run /updatefirstmate to refresh this host's copy, or push that commit first"
  # ff_target publishes its verdict in FF_STATUS, so it must run in THIS shell.
  report=$(mktemp "${TMPDIR:-/tmp}/fm-remote-sync.XXXXXX") || die "cannot stage the sync report"
  ff_target "$TARGET_HOME" "remote home" "$commit" yes yes "$id" "$TARGET_HOME/state" > "$report" 2>&1
  out=$(cat "$report")
  rm -f "$report"
  printf '%s\n' "$out" | sed -n '/^FACTORY_DEFAULTS:/p' >&2
  case "$FF_STATUS" in
    # instr= names the watched instruction paths this advance changed, with no
    # spaces so the whole result stays one parseable line. The parent needs it to
    # decide whether the running agent must reload; an older parent ignores the
    # suffix, and an older HOST omits it, which a parent must read as unknown
    # rather than as "nothing changed".
    updated) printf 'synced: %s instr=%s\n' "$commit" "$(printf '%s' "$FF_INSTR" | tr -d ' ')" ;;
    current) printf 'current: %s\n' "$commit" ;;
    *) die "remote secondmate home sync skipped: ${out#remote home: skipped: }" ;;
  esac
}

cmd_update() {
  local id=$1 update_out root_status
  validate_id "$id"
  validate_home "$id"
  if ! update_out=$(FM_HOME="$CONTROL_ROOT" FM_ROOT_OVERRIDE="$CONTROL_ROOT" \
    "$SCRIPT_DIR/fm-update.sh" 2>&1); then
    [ -z "$update_out" ] || printf '%s\n' "$update_out" >&2
    die "remote code root update failed"
  fi
  root_status=$(printf '%s\n' "$update_out" | grep '^firstmate:' | tail -1)
  case "$root_status" in
    'firstmate: updated '*|'firstmate: already current'*) ;;
    *)
      [ -z "$update_out" ] || printf '%s\n' "$update_out" >&2
      die "remote code root did not complete a safe origin update"
      ;;
  esac
  fm_factory_defaults_diagnostics "remote code root" "$update_out"
  cmd_sync "$id"
}

cmd_retire() {
  local id=$1 force=${2:-}
  validate_id "$id"
  validate_home "$id"
  [ -z "$force" ] || [ "$force" = --force ] || usage
  remote_endpoint_require_current "$id"
  FM_HOME="$TARGET_HOME" FM_ROOT_OVERRIDE="$CONTROL_ROOT" FM_STATE_OVERRIDE="$TARGET_HOME/state" \
    FM_CONFIG_OVERRIDE="$TARGET_HOME/config" "$SCRIPT_DIR/fm-guard.sh" || true
  if [ -n "$force" ]; then
    FM_HOME="$CONTROL_ROOT" FM_ROOT_OVERRIDE="$CONTROL_ROOT" \
      FM_STATE_OVERRIDE="$CONTROL_STATE" FM_DATA_OVERRIDE="$CONTROL_DATA" \
      FM_CONFIG_OVERRIDE="$TARGET_HOME/config" FM_TEARDOWN_GUARD_DONE=1 \
      "$SCRIPT_DIR/fm-teardown.sh" "$id" --force
  else
    FM_HOME="$CONTROL_ROOT" FM_ROOT_OVERRIDE="$CONTROL_ROOT" \
      FM_STATE_OVERRIDE="$CONTROL_STATE" FM_DATA_OVERRIDE="$CONTROL_DATA" \
      FM_CONFIG_OVERRIDE="$TARGET_HOME/config" FM_TEARDOWN_GUARD_DONE=1 \
      "$SCRIPT_DIR/fm-teardown.sh" "$id"
  fi
}

case "${1:-}" in
  launch) shift; [ "$#" -ge 5 ] && [ "$#" -le 6 ] || usage; cmd_launch "$@" ;;
  relaunch) shift; [ "$#" -eq 4 ] || usage; cmd_relaunch "$@" ;;
  state)
    shift
    case "$#:${2:-}" in 1:|2:--with-route) ;; *) usage ;; esac
    validate_id "$1"; validate_home "$1"; state_value "$@" ;;
  route) shift; [ "$#" -eq 1 ] || usage; cmd_route "$1" ;;
  send) shift; [ "$#" -ge 2 ] && [ "$#" -le 3 ] || usage; cmd_send "$@" ;;
  key) shift; [ "$#" -eq 2 ] || usage; cmd_key "$@" ;;
  capture) shift; [ "$#" -ge 1 ] && [ "$#" -le 2 ] || usage; cmd_capture "$@" ;;
  observe) shift; [ "$#" -eq 1 ] || usage; cmd_observe "$@" ;;
  sync) shift; [ "$#" -ge 1 ] && [ "$#" -le 2 ] || usage; cmd_sync "$@" ;;
  update) shift; [ "$#" -eq 1 ] || usage; cmd_update "$@" ;;
  retire) shift; [ "$#" -ge 1 ] && [ "$#" -le 2 ] || usage; cmd_retire "$@" ;;
  ''|-h|--help|help) usage ;;
  *) die "unknown command: $1" ;;
esac
