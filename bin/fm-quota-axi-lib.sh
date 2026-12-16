# shellcheck shell=bash
# Shared quota-axi compatibility floor for the bootstrap diagnostic, the
# --json snapshot validator, and the provider-row join dispatch consumers use.
# Usage: . bin/fm-quota-axi-lib.sh
#
# FM_QUOTA_AXI_MIN follows the axi-family floor policy owned beside the floor
# constants in bin/fm-bootstrap.sh.
#
# This file is the single owner of that version number. bin/fm-bootstrap.sh
# turns an absent binary into the operator-facing MISSING diagnostic and an
# incompatible installed build into OUTDATED, which keeps an older build from
# reaching a dispatch intake at all.
#
# Snapshot schemas: fm_quota_json_valid accepts quota-axi schema 5 (one row per
# provider, no accountKey) and schema 6 (every row carries accountKey, unique on
# provider + accountKey; quota-axi emits it once any provider expands to more
# than one account). Schema 5 keeps its exact pre-schema-6 rules so an older
# quota-axi keeps working unchanged. FM_QUOTA_ROW_JQ is the one join used to
# bind a candidate to its row under either schema.

FM_QUOTA_AXI_MIN=0.1.51
FM_QUOTA_PROVIDER_ID_RE='^[a-z0-9]+(-[a-z0-9]+)*\z'

# The eligibility section of .agents/skills/quota-array-dispatch/SKILL.md
# owns the account-matching contract these jq definitions implement.
# Prepend them to a consumer's program:
#   quota_lane($harness; $model)   the candidate's account key, or "" when none
#                                  is identified by the contract.
#   quota_row($snapshot; $provider; $lane)
#                                  the one provider row the candidate binds to,
#                                  or null; schema 5 ignores $lane.
# shellcheck disable=SC2016,SC2034  # jq program text, not shell expansion; read by the sourcing consumers
FM_QUOTA_ROW_JQ='
  def quota_lane($harness; $model):
    if $harness == "codex" then "codex-home"
    else "" end;
  def quota_row($snapshot; $provider; $lane):
    ([$snapshot.providers[]? | select(.provider == $provider)]) as $rows |
    if $snapshot.schemaVersion == 6 then
      (([$rows[] | select(.accountKey == $lane)] | first) //
       ([$rows[] | select(.accountKey == "default")] | first) // null)
    else ($rows | first) // null
    end;
'

# fm_quota_axi_version_compatible <version-output>
# True when the printed `quota-axi --version` text meets FM_QUOTA_AXI_MIN.
# Callers that already captured a bounded --version pass that text here so they
# do not launch a second, unbounded version probe.
fm_quota_axi_version_compatible() {
  local output=${1-} parts major minor patch extra
  local min_major min_minor min_patch min_extra
  parts=$(printf '%s\n' "$output" |
    sed -n 's/.*\([0-9][0-9]*\)\.\([0-9][0-9]*\)\.\([0-9][0-9]*\).*/\1 \2 \3/p' |
    head -1)
  IFS=' ' read -r major minor patch extra <<< "$parts"
  # An unparseable version is incompatible, never assumed current, so a
  # development or vendored build cannot pass a floor it was never checked against.
  [ -n "$major" ] && [ -n "$minor" ] && [ -n "$patch" ] && [ -z "$extra" ] || return 1
  # The floor is compared from FM_QUOTA_AXI_MIN so bumping it needs one edit.
  IFS='.' read -r min_major min_minor min_patch min_extra <<< "$FM_QUOTA_AXI_MIN"
  [ -n "$min_major" ] && [ -n "$min_minor" ] && [ -n "$min_patch" ] && [ -z "$min_extra" ] || return 1
  [ "$major" -gt "$min_major" ] && return 0
  [ "$major" -eq "$min_major" ] || return 1
  [ "$minor" -gt "$min_minor" ] && return 0
  [ "$minor" -eq "$min_minor" ] || return 1
  [ "$patch" -ge "$min_patch" ]
}

fm_quota_axi_compatible() {
  local timeout=${1:-} output
  command -v quota-axi >/dev/null 2>&1 || return 1
  if [ -n "$timeout" ]; then
    case "$timeout" in
      ''|*[!0-9]*|0) return 1 ;;
    esac
    [ "$(type -t fm_run_timed)" = function ] || return 1
    output=$(fm_run_timed "$timeout" quota-axi --version 2>/dev/null </dev/null) || return 1
  else
    output=$(quota-axi --version 2>/dev/null </dev/null) || return 1
  fi
  fm_quota_axi_version_compatible "$output"
}

fm_quota_json_valid() {
  jq -se --arg provider_re "$FM_QUOTA_PROVIDER_ID_RE" '
    length == 1 and
    (.[0] | type) == "object" and
    (.[0] |
      (.providers | type) == "array" and
      (if .schemaVersion == 5 then
         (([.providers[].provider] | length) == ([.providers[].provider] | unique | length))
       elif .schemaVersion == 6 then
         all(.providers[];
           (.accountKey | type) == "string" and
           (.accountKey | length) > 0 and
           ((.accountKey | test("\\s")) | not)) and
         (([.providers[] | [.provider, .accountKey]] | length) ==
          ([.providers[] | [.provider, .accountKey]] | unique | length))
       else false
       end) and
      all(.providers[];
      (.provider | type) == "string" and
      (.provider | test($provider_re)) and
      (.quotaSemantics | type) == "object" and
      (.quotaSemantics.status as $semantics_status |
        (["known", "partial", "unknown"] | index($semantics_status)) != null and
        (.quotaSemantics.effectiveAvailability | type) == "array" and
        (if $semantics_status == "known" then
           ((.quotaSemantics.effectiveAvailability | length) > 0 and
            all(.quotaSemantics.effectiveAvailability[];
              .status == "known" or .status == "unknown"
            ))
         elif $semantics_status == "unknown" then
           all(.quotaSemantics.effectiveAvailability[]; .status == "unknown")
         else true
         end) and
        all(.quotaSemantics.effectiveAvailability[];
          type == "object" and
          (.scope | type) == "string" and
          (.scope | length) > 0 and
          ((.scope | test("^\\s|\\s$")) | not) and
          ((.status == "known" and
            (.runway.status as $runway_status |
            ((.effectivePercentRemaining | type) == "number" and
             .effectivePercentRemaining >= 0 and
             .effectivePercentRemaining <= 100 and
             (.runway | type) == "object" and
             ($runway_status | type) == "string" and
             (["through_reset", "projected_exhaustion", "exhausted_now", "unknown"] |
               index($runway_status)) != null))) or
           (.status == "unknown" and
            (has("effectivePercentRemaining") | not) and
            ((has("runway") | not) or
             ((.runway | type) == "object" and
              (.runway.status as $unknown_runway_status |
               (["unknown", "exhausted_now"] | index($unknown_runway_status)) != null)))))
        )
      )
    )
    )
  ' >/dev/null 2>&1
}

# Read the same native account as the dispatch selectors. The account-wide
# bound identifies the weekly allowance shared by new Codex launches, even
# when another window is currently limiting or code review has its own week.
fm_quota_codex_weekly_sample() {  # <snapshot on stdin>; outputs low|available balance refreshedAt|- credits|-
  local snapshot floor=${FM_QUOTA_WEEKLY_FLOOR:-6}
  [[ $floor =~ ^[0-9]{1,3}([.][0-9]+)?$ ]] || floor=6
  snapshot=$(cat) || return 1
  fm_quota_json_valid <<< "$snapshot" || return 1
  jq -e --argjson floor "$floor" "$FM_QUOTA_ROW_JQ"'
    quota_row(.; "codex"; quota_lane("codex"; "")) as $account |
    ([$account.quotaSemantics.effectiveAvailability[]?
      | select(.scope == "all_models") | .boundedBy[]?]) as $bounds |
    select($account.state.status == "fresh" and $account.state.stale != true) |
    [$account.windows[]? |
      select(
        .kind == "weekly" and (.percentRemaining | type == "number") and
        (.id as $id | ($bounds | index($id)) != null)) | .percentRemaining] |
    min | select(. != null) |
    [if . <= $floor then "low" else "available" end, .,
     ($account.state.refreshedAt // $account.refreshedAt //
       (if $account.state.reused == true then "unavailable" else "-" end)),
     ($account.credits.remaining | if type == "number" and . >= 0 then floor else "-" end)] | @tsv
  ' -r <<< "$snapshot" 2>/dev/null
}

# Fresh worker admission treats unknown quota as neutral.
fm_quota_codex_weekly_low() {  # <schema 5 or 6 snapshot on stdin>
  local sample
  sample=$(fm_quota_codex_weekly_sample) && [[ "$sample" = low$'\t'* ]]
}

# The watcher's completion lock owns writes. The attempt and last known
# verdict survive watcher handovers, including failed reads. Consumers only
# act on the current unexpired observation.
fm_codex_weekly_read() {  # <state-dir>; outputs through FM_CODEX_WEEKLY_* variables
  FM_CODEX_WEEKLY_ATTEMPT=0 FM_CODEX_WEEKLY_STATE=unknown FM_CODEX_WEEKLY_BALANCE=-
  FM_CODEX_WEEKLY_OBSERVED=0 FM_CODEX_WEEKLY_EPISODE=0 FM_CODEX_WEEKLY_LAST=unknown
  local file="$1/.codex-weekly-quota"
  [ -f "$file" ] && [ ! -L "$file" ] &&
    read -r FM_CODEX_WEEKLY_ATTEMPT FM_CODEX_WEEKLY_STATE FM_CODEX_WEEKLY_BALANCE \
      FM_CODEX_WEEKLY_OBSERVED FM_CODEX_WEEKLY_EPISODE FM_CODEX_WEEKLY_LAST < "$file" &&
    [[ "$FM_CODEX_WEEKLY_ATTEMPT:$FM_CODEX_WEEKLY_OBSERVED:$FM_CODEX_WEEKLY_EPISODE" =~ ^[0-9]{1,11}:[0-9]{1,11}:[0-9]{1,11}$ ]] || return 1
  case "$FM_CODEX_WEEKLY_LAST" in low|available|unknown) ;; *) return 1 ;; esac
}

# A captain's order to keep working through the current low episode reads as
# available, so dispatch, parking and resume all follow it until the next episode.
fm_codex_weekly_is() {  # <state-dir> <low|available>
  local now state
  # Parking follows the floor's own verdict. Its reading is often older than
  # one recheck: quota-axi reuses a sample for that long and the watcher reads
  # once per recheck. On 11 Dec a worker the floor interrupted every ten
  # minutes was never parked by the stricter test and kept spending credits.
  if [ "$2" = low ]; then
    fm_quota_floor_quiet "$1" && [[ "$FM_CODEX_WEEKLY_BALANCE" =~ ^[0-9]{1,3}([.][0-9]+)?$ ]]
    return
  fi
  fm_codex_weekly_read "$1" &&
    [[ "$FM_CODEX_WEEKLY_BALANCE" =~ ^[0-9]{1,3}([.][0-9]+)?$ ]] || return 1
  state=$FM_CODEX_WEEKLY_STATE
  [ "$state" != low ] || ! fm_quota_floor_ordered "$1" || state=available
  [ "$state" = "$2" ] || return 1
  now=${EPOCHSECONDS:-$(fm_platform_epoch)} || return 1
  [ "$FM_CODEX_WEEKLY_OBSERVED" -le "$now" ] &&
    [ "$((now - FM_CODEX_WEEKLY_OBSERVED))" -lt "$FM_DISPATCH_QUOTA_RECHECK_SECONDS" ]
}

# bin/fm-quota-floor.sh records the captain's order as the episode it covers,
# optionally with a reserve of additional credits the order must not spend:
# the order holds only while the watcher's last credit reading, under an hour
# old, stays above that reserve.
fm_quota_floor_ordered() {  # <state-dir>; after fm_codex_weekly_read
  local order='' reserve='' observed='' credits='' now
  [ "$FM_CODEX_WEEKLY_EPISODE" != 0 ] || return 1
  { IFS= read -r order; IFS= read -r reserve || :; } 2>/dev/null < "$1/.quota-floor-order" || return 1
  [ "$order" = "$FM_CODEX_WEEKLY_EPISODE" ] || return 1
  reserve=${reserve#keep_credits=}
  [ -n "$reserve" ] || return 0
  [[ "$reserve" =~ ^[0-9]{1,12}$ ]] || return 1
  read -r observed credits 2>/dev/null < "$1/.codex-credits" || return 1
  [[ "$observed:$credits" =~ ^[0-9]{1,11}:[0-9]{1,12}$ ]] || return 1
  now=${EPOCHSECONDS:-$(fm_platform_epoch)} || return 1
  [ "$observed" -le "$now" ] && [ "$((now - 10#$observed))" -lt 3600 ] &&
    [ "$credits" -gt "$reserve" ]
}

# The floor prevents Codex launch and resume. The wake library filters
# primary delivery separately so the reserve notice can still be presented.
# A stale low reading does not start it.
# A read in progress or failed keeps the last verdict, so only a balance above
# the floor, a watcher that stopped checking or the captain's order ends it.
fm_quota_floor_quiet() {  # <state-dir>
  local now
  fm_codex_weekly_read "$1" && [ "$FM_CODEX_WEEKLY_LAST" = low ] || return 1
  fm_quota_floor_ordered "$1" && return 1
  now=${EPOCHSECONDS:-$(fm_platform_epoch)} || return 1
  [ "$((now - FM_CODEX_WEEKLY_ATTEMPT))" -lt 3600 ] || return 1
  case "$FM_CODEX_WEEKLY_STATE" in
    low) [ "$((now - FM_CODEX_WEEKLY_OBSERVED))" -lt 3600 ] ;;
    unknown) ;;
    *) return 1 ;;
  esac
}

# A parked job, relay or manual recovery can target Codex even when the
# previous worker used another harness. Reuse the watcher's episode and
# credit order. A failed refresh inside an active episode stays protected.
fm_quota_admit_replacement() {  # <state-dir> <target harness> <task>
  case "$2" in codex*) ;; *) return 0 ;; esac
  fm_quota_floor_quiet "$1" || return 0
  printf 'deferred: task %s waits for a fresh Codex weekly balance above the floor\n' "$3" >&2
  return 75
}

# The floor protects Codex usage. A primary that holds the session lock on
# another harness keeps its wakes; an unknown owner stays quiet as before.
fm_quota_floor_quiets_primary() {  # <state-dir> [verified harness]
  local pid='' comm args
  fm_quota_floor_quiet "$1" || return 1
  case "${2:-}" in codex) return 0 ;; '') ;; *) return 1 ;; esac
  { IFS= read -r pid; } 2>/dev/null < "$1/.lock" || return 0
  [[ "$pid" =~ ^[0-9]{1,10}$ ]] || return 0
  comm=$(ps -o comm= -p "$pid" 2>/dev/null) || return 0
  case "${comm##*/}" in
    *codex*) return 0 ;;
    *claude*) return 1 ;;
    node*|python*)
      args=$(ps -o args= -p "$pid" 2>/dev/null) || return 0
      case "$args" in *codex*) return 0 ;; *claude*) return 1 ;; esac ;;
  esac
  return 0
}

fm_quota_floor_notice_text() {  # <weekly balance> <language>
  local balance=$1
  if [[ ! "$balance" =~ ^[0-9]{1,3}([.][0-9]+)?$ ]]; then
    case "${2%%[-_]*}" in
      [eE][sS]) printf 'La última lectura de cuota semanal de Codex fue baja. Firstmate conserva los avisos y mantiene en pausa el trabajo de Codex mientras verifica la cuota.' ;;
      *) printf 'The last Codex weekly reading was low. Firstmate is retaining pending notices and keeping Codex work paused while it checks the balance.' ;;
    esac
    return 0
  fi
  case "${2%%[-_]*}" in
    [eE][sS]) printf 'Cuota semanal de Codex al %s %%. Firstmate queda en pausa para Codex. Los avisos pendientes se conservan hasta que se recupere la cuota o se autorice continuar. Consulta bin/fm-quota-floor.sh status.' "$balance" ;;
    *) printf 'Codex weekly balance is %s%%. Firstmate paused Codex work. Pending notices are retained until the balance recovers or the captain authorizes continuation. Check bin/fm-quota-floor.sh status.' "$balance" ;;
  esac
}

# Keep a monotonic transition number across authorized windows within one
# low episode. The wake queue lock serializes publication and rearming.
fm_quota_floor_mark_locked() {  # <state-dir> <active episode or 0> <transition number>
  local marker="$1/.codex-weekly-notice-quiet" tmp
  tmp=$(mktemp "$marker.XXXXXX") || return 1
  if ! printf '%s\n%s\n' "$2" "$3" > "$tmp" || ! _fm_atomic_replace "$tmp" "$marker"; then
    rm -f -- "$tmp"
    return 1
  fi
}

fm_quota_floor_rearm() (  # <state-dir>
  [ -f "$1/.codex-weekly-notice-quiet" ] || exit 0
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
  trap 'fm_lock_release "$FM_WAKE_QUEUE_LOCK"' EXIT
  fm_quota_floor_rearm_locked "$1"
)

fm_quota_floor_rearm_locked() {  # <state-dir>
  local marker="$1/.codex-weekly-notice-quiet" active='' serial=0
  [ -f "$marker" ] && [ ! -L "$marker" ] || return 0
  { IFS= read -r active && IFS= read -r serial; } < "$marker" || serial=0
  [ -n "$active" ] && [ "$active" != 0 ] || return 0
  # A failed read is not evidence of recovery. An order whose reserve
  # was never available does not create a new quiet transition either.
  if fm_quota_floor_quiet "$1" || [ "$FM_CODEX_WEEKLY_LAST" = unknown ]; then return 0; fi
  [[ "$serial" =~ ^[0-9]{1,11}$ ]] || serial=0
  fm_quota_floor_mark_locked "$1" 0 "$serial"
}

fm_codex_weekly_write() {  # <state-dir> <attempt> <verdict> <balance> <observed> <episode> <last-known>
  local file="$1/.codex-weekly-quota" temp
  shift
  temp=$(mktemp "$file.XXXXXX") || return 1
  if ! printf '%s %s %s %s %s %s\n' "$@" > "$temp" || ! _fm_atomic_replace "$temp" "$file"; then
    rm -f -- "$temp"
    return 1
  fi
}

fm_quota_single_provider_table() {
  printf '%s\n' \
    'claude claude' \
    'codex codex'
}

# Reads the whole table before answering: leaving the loop early closes the
# pipe mid-write, and where SIGPIPE is ignored the writer prints a broken-pipe
# error on stderr.
fm_quota_single_provider_for_harness() {
  local harness provider found=''
  while read -r harness provider; do
    [ -z "$found" ] && [ "$harness" = "$1" ] && found=$provider || :
  done < <(fm_quota_single_provider_table)
  [ -n "$found" ] || return 1
  printf '%s\n' "$found"
}

fm_quota_provider_for_harness() {
  case "$1" in
    claude)       printf 'claude\n' ;;
    codex)        printf 'codex\n' ;;
    *)            return 1 ;;
  esac
}
