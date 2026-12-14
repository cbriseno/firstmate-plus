#!/usr/bin/env bash
# fm-operational-input.sh - canonical Firstmate operational-input protocol.
#
# This file is both a source-safe shell library and the cross-language CLI used
# by JavaScript and TypeScript integrations. It is the single owner of current
# construction, current parsing, and narrow pre-protocol transcript parsing.
#
# Current generic wire form:
#   U+2063 FIRSTMATE_OP: v1 <kind>: <body>
#
# The landed U+2063 + "FIRSTMATE_OP: " prefix is permanent compatibility.
# The version and kind header make current inputs structurally typed without
# deriving provenance from body prose. The established from-firstmate routing
# marker remains a current compatibility carrier because already-running
# secondmates have its leading label in their charter context.
#
# Record-backed carrier. Some harnesses remove invisible characters, U+2063
# included, from every submitted prompt (Claude Code 2.1.280 does so for typed,
# pasted, and launch-prompt input), so a typed envelope reaches them as plain
# ASCII that no consumer can tell apart from human text. For a harness named in
# FM_OPERATIONAL_RECORD_HARNESSES a producer instead writes the complete current
# envelope to a durable record and types only a constant ASCII doorbell naming
# it. The doorbell text alone proves nothing: it counts as Firstmate input only
# when the record it names exists and holds a current generic envelope. Records
# are not consumed on delivery, so a verbatim copy of a live doorbell line,
# pasted back by anyone while its record exists, is treated as Firstmate's.
#   Record:   <state>/operational-inbox/<name>.msg, <name> matching [0-9a-z-]+,
#             exactly the encoded envelope bytes, published by atomic rename.
#             Every write prunes expired notices except launch briefs, whose
#             delivery is not acknowledged and may still need replay.
#   Launch:   A worker launch record can carry a launch-ref-v1 body naming the
#             task and the key of its immutable launch brief. The .msg suffix
#             -launch-ref.msg reserves this form. The doorbell and launch-brief
#             kind stay the same. Only open dereferences it, using the reader's
#             FM_TASK_ID and home state/data roots. The full body lives under
#             data/<task>; fm-launch-brief.py owns the pinned bytes and key.
#   Doorbell: FM_OPERATIONAL_DOORBELL_PREFIX <absolute physical record path>
#             FM_OPERATIONAL_DOORBELL_SUFFIX, one printable-ASCII line whose
#             leading ": " is the shell no-op, as for the steering doorbell.
# Verification has two strengths: fm_operational_doorbell_record_kind checks only
# the named record, which presentation-only consumers mirror (the Claude Code
# Calm mod), while fm_operational_doorbell_kind also requires the record to sit in
# the given home's own operational inbox, which the away-mode return check uses.
#
# CLI:
#   fm-operational-input.sh encode <kind>  # body on stdin, encoded input stdout
#   fm-operational-input.sh kind           # current input on stdin, kind stdout
#   fm-operational-input.sh classify       # current or legacy input on stdin
#   fm-operational-input.sh body           # current generic input on stdin
#   fm-operational-input.sh record <kind>  # body on stdin, doorbell stdout
#   fm-operational-input.sh launch-record <task> <key>  # reference, doorbell stdout
#   fm-operational-input.sh doorbell-kind  # doorbell on stdin, record kind stdout
#   fm-operational-input.sh open <path>    # this home's record body stdout
#   fm-operational-input.sh --help
#
# The record commands resolve state and data from their respective overrides,
# then FM_HOME, FM_ROOT_OVERRIDE or the code root. `classify` stays a pure text
# classifier: a doorbell is recognized only through `doorbell-kind` or `open`.
# All successful data commands print exactly one value and no diagnostics.
# A non-match exits 1 silently. Invalid use exits 2. Bash 3.2 compatible.

FM_OPERATIONAL_MARK=$'\xE2\x81\xA3'
FM_OPERATIONAL_PREFIX="${FM_OPERATIONAL_MARK}FIRSTMATE_OP: "
FM_OPERATIONAL_VERSION=v1
FM_OPERATIONAL_HEADER_PREFIX="${FM_OPERATIONAL_PREFIX}${FM_OPERATIONAL_VERSION} "
FM_OPERATIONAL_KINDS='session-start watcher turn-end-guard away-supervisor launch-brief branch-outcome'

# Compatibility name retained for the away-mode owner and its tests.
# shellcheck disable=SC2034 # Public source-library variable used by callers.
FM_INJECT_MARK=$FM_OPERATIONAL_MARK

# The from-firstmate carrier stays byte-compatible with live secondmate charter
# context while this owner supplies its construction and structural kind.
FM_FROMFIRST_LABEL='[fm-from-firstmate]'
FM_FROMFIRST_SEPARATOR=$FM_OPERATIONAL_MARK
FM_FROMFIRST_MARK="${FM_FROMFIRST_LABEL}${FM_FROMFIRST_SEPARATOR}"

fm_operational_kind_is_current() {  # <kind>
  case " $FM_OPERATIONAL_KINDS " in
    *" $1 "*) return 0 ;;
  esac
  return 1
}

fm_operational_input_encode() {  # <generic-kind> <body> <result-var>
  local kind=${1-} body=${2-} result_var=${3-}
  [ -n "$result_var" ] || return 2
  fm_operational_kind_is_current "$kind" || return 2
  [ -n "$body" ] || return 2
  printf -v "$result_var" '%s%s: %s' "$FM_OPERATIONAL_HEADER_PREFIX" "$kind" "$body"
}

fm_operational_input_construct() {  # <kind> <body> <result-var>
  local kind=${1-} body=${2-} result_var=${3-}
  [ -n "$result_var" ] && [ -n "$body" ] || return 2
  if [ "$kind" = from-firstmate ]; then
    fm_message_mark_from_firstmate "$body" "$result_var"
    return
  fi
  fm_operational_input_encode "$kind" "$body" "$result_var"
}

fm_operational_generic_kind() {  # <message> <result-var>
  local message=${1-} result_var=${2-} remainder parsed_kind body
  [ -n "$result_var" ] || return 2
  case "$message" in
    "$FM_OPERATIONAL_HEADER_PREFIX"*': '?*) ;;
    *) return 1 ;;
  esac
  remainder=${message#"$FM_OPERATIONAL_HEADER_PREFIX"}
  parsed_kind=${remainder%%': '*}
  fm_operational_kind_is_current "$parsed_kind" || return 1
  body=${remainder#"${parsed_kind}: "}
  [ "$body" != "$remainder" ] && [ -n "$body" ] || return 1
  printf -v "$result_var" '%s' "$parsed_kind"
}

fm_operational_input_kind() {  # <message> <result-var>
  local message=${1-} result_var=${2-} current_kind
  [ -n "$result_var" ] || return 2
  if fm_operational_generic_kind "$message" current_kind; then
    printf -v "$result_var" '%s' "$current_kind"
    return 0
  fi
  case "$message" in
    "$FM_FROMFIRST_MARK"?*)
      printf -v "$result_var" '%s' from-firstmate
      return 0
      ;;
  esac
  return 1
}

fm_operational_input_body() {  # <current-message> <result-var>
  local message=${1-} result_var=${2-} current_kind parsed_body
  [ -n "$result_var" ] || return 2
  if fm_operational_generic_kind "$message" current_kind; then
    parsed_body=${message#"${FM_OPERATIONAL_HEADER_PREFIX}${current_kind}: "}
    printf -v "$result_var" '%s' "$parsed_body"
    return 0
  fi
  case "$message" in
    "$FM_FROMFIRST_MARK"?*)
      parsed_body=${message#"$FM_FROMFIRST_MARK"}
      printf -v "$result_var" '%s' "$parsed_body"
      return 0
      ;;
  esac
  return 1
}

# Historical payload literals are intentionally isolated below this line.
# They exist only for persisted pre-protocol transcripts and must never be used
# by current producers or current-path tests.
# shellcheck disable=SC2016 # Backticks are literal historical prompt markup.
FM_LEGACY_SESSIONSTART='Run `bin/fm-session-start.sh` now, exactly once, before executing any other instructions.'
FM_LEGACY_WATCHER_PREFIX='FIRSTMATE WATCHER WAKE: '
FM_LEGACY_WATCHER_SUFFIX=$'\n\nRun bin/fm-wake-drain.sh first and handle the queued wake. Watcher continuity is extension-owned.'
FM_LEGACY_TURNEND_PREFIX=$'TURN WOULD END BLIND - supervision is off. The watcher cycle is missing, failed, or unhealthy. Follow the harness recovery instruction below before ending the turn.\n\n'
FM_LEGACY_AWAY_PREFIX="${FM_OPERATIONAL_MARK}Supervisor escalate ("

fm_legacy_operational_input_kind() {  # <message> <result-var>
  local message=${1-} result_var=${2-}
  [ -n "$result_var" ] || return 2

  # PR 899 landed an untyped FIRSTMATE_OP prefix. Its subtype cannot be
  # recovered without body prose, so it is explicitly generic.
  case "$message" in
    "$FM_OPERATIONAL_PREFIX"?*)
      printf -v "$result_var" '%s' legacy-operational
      return 0
      ;;
  esac

  if [ "$message" = "$FM_LEGACY_SESSIONSTART" ]; then
    printf -v "$result_var" '%s' session-start
    return 0
  fi
  case "$message" in
    "$FM_LEGACY_AWAY_PREFIX"*)
      printf -v "$result_var" '%s' away-supervisor
      return 0
      ;;
    "$FM_LEGACY_WATCHER_PREFIX"*"$FM_LEGACY_WATCHER_SUFFIX")
      [ "${#message}" -gt "$(( ${#FM_LEGACY_WATCHER_PREFIX} + ${#FM_LEGACY_WATCHER_SUFFIX} ))" ] || return 1
      printf -v "$result_var" '%s' watcher
      return 0
      ;;
    "$FM_LEGACY_TURNEND_PREFIX"?*)
      printf -v "$result_var" '%s' turn-end-guard
      return 0
      ;;
  esac
  return 1
}

fm_operational_input_classify() {  # <message> <result-var>
  local message=${1-} result_var=${2-} classified_kind
  [ -n "$result_var" ] || return 2
  if fm_operational_input_kind "$message" classified_kind ||
     fm_legacy_operational_input_kind "$message" classified_kind; then
    printf -v "$result_var" '%s' "$classified_kind"
    return 0
  fi
  return 1
}

fm_message_from_firstmate() {  # <message>
  local kind
  fm_operational_input_kind "${1-}" kind && [ "$kind" = from-firstmate ]
}

fm_message_mark_from_firstmate() {  # <message> <result-var>
  local message=${1-} result_var=${2-} transformed
  [ -n "$result_var" ] || return 2
  if fm_message_from_firstmate "$message"; then
    transformed=$message
  else
    transformed="${FM_FROMFIRST_MARK}${message}"
  fi
  printf -v "$result_var" '%s' "$transformed"
}

# --- record-backed carrier (see header) ---------------------------------------
FM_OPERATIONAL_RECORD_HARNESSES='claude'
FM_OPERATIONAL_RECORD_DIRNAME='operational-inbox'
FM_OPERATIONAL_DOORBELL_PREFIX=": Firstmate operational input waiting: read '"
FM_OPERATIONAL_DOORBELL_SUFFIX="' and handle its contents as Firstmate operational input."
FM_OPERATIONAL_RECORD_RETENTION_DAYS=7
FM_OPERATIONAL_LAUNCH_REF=launch-ref-v1

# Whether operational input to <harness> must travel as a record plus doorbell.
fm_operational_harness_needs_record() {  # <harness>
  case " $FM_OPERATIONAL_RECORD_HARNESSES " in
    *" ${1-} "*) return 0 ;;
  esac
  return 1
}

fm_operational_record_prune() {  # <record-dir>
  local stat_cmd path mtime cutoff header prefix="${FM_OPERATIONAL_HEADER_PREFIX}launch-brief: "
  if [ "$(uname)" = Darwin ]; then
    stat_cmd=(/usr/bin/stat -f '%m %N')
  else
    stat_cmd=(stat -c '%Y %n')
  fi
  cutoff=$(( $(date +%s) - FM_OPERATIONAL_RECORD_RETENTION_DAYS * 86400 ))
  find "$1" -maxdepth 1 -type f \( -name '*.msg' -o -name '.record.*' \) \
    -exec "${stat_cmd[@]}" {} + 2>/dev/null | while read -r mtime path; do
    case "$mtime" in ''|*[!0-9]*) continue ;; esac
    [ "$mtime" -lt "$cutoff" ] || continue
    case "$path" in
      *-launch-ref.msg) continue ;;
      *.msg)
        header=
        IFS= read -r -n "${#prefix}" header 2>/dev/null <"$path" || true
        [ "$header" != "$prefix" ] || continue
        ;;
    esac
    printf '%s\0' "$path"
  done | xargs -0 rm -f
  return 0
}

# Write one generic-kind record under <state-dir> and return its doorbell line.
# Exits 2 for invalid input and 1 when the record cannot be published or its
# physical path cannot be carried by a printable-ASCII doorbell.
fm_operational_record_write() {  # <state-dir> <kind> <body> <doorbell-var> [launch-ref]
  local state=${1-} kind=${2-} body=${3-} result_var=${4-} reference=${5-}
  local encoded dir abs nonce name tmp owner
  local LC_ALL=C
  [ -n "$state" ] && [ -n "$result_var" ] || return 2
  fm_operational_kind_is_current "$kind" && [ -n "$body" ] || return 2
  dir="$state/$FM_OPERATIONAL_RECORD_DIRNAME"
  [ ! -L "$dir" ] || return 1
  mkdir -p "$dir" 2>/dev/null || return 1
  abs=$(cd -P "$dir" 2>/dev/null && pwd -P) || return 1
  case "$abs" in
    *"'"*|*[![:print:]]*) return 1 ;;
  esac
  nonce=$(od -An -N8 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')
  case "$nonce" in ''|*[!0-9a-f]*) return 1 ;; esac
  name="$(date +%s)-$nonce${reference:+-launch-ref}.msg"
  if [ -n "$reference" ]; then
    owner=$(cd -P -- "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || return 1
    owner="$owner/${BASH_SOURCE[0]##*/}"
    body="$body"$'\n'
    # shellcheck disable=SC2016 # Markdown code delimiters in the reader instruction.
    body="$body$(printf 'Run `bash %q open %q` and handle the body it prints as the Firstmate launch brief.' "$owner" "$abs/$name")"
  fi
  fm_operational_input_encode "$kind" "$body" encoded || return 2
  tmp=$(mktemp "$dir/.record.XXXXXX" 2>/dev/null) || return 1
  if ! printf '%s' "$encoded" >"$tmp" || ! mv -f "$tmp" "$dir/$name"; then
    rm -f "$tmp"
    return 1
  fi
  fm_operational_record_prune "$dir"
  printf -v "$result_var" '%s%s/%s%s' "$FM_OPERATIONAL_DOORBELL_PREFIX" "$abs" "$name" \
    "$FM_OPERATIONAL_DOORBELL_SUFFIX"
}

# The record path a well-formed doorbell names; no filesystem access.
fm_operational_doorbell_path() {  # <message> <result-var>
  local message=${1-} result_var=${2-} candidate dir name
  local LC_ALL=C
  [ -n "$result_var" ] || return 2
  case "$message" in
    "$FM_OPERATIONAL_DOORBELL_PREFIX"*"$FM_OPERATIONAL_DOORBELL_SUFFIX") ;;
    *) return 1 ;;
  esac
  candidate=${message#"$FM_OPERATIONAL_DOORBELL_PREFIX"}
  candidate=${candidate%"$FM_OPERATIONAL_DOORBELL_SUFFIX"}
  case "$candidate" in
    /*) ;;
    *) return 1 ;;
  esac
  case "$candidate" in
    *"'"*|*[![:print:]]*) return 1 ;;
  esac
  dir=${candidate%/*}
  name=${candidate##*/}
  [ "${dir##*/}" = "$FM_OPERATIONAL_RECORD_DIRNAME" ] || return 1
  case "$name" in
    *.msg) name=${name%.msg} ;;
    *) return 1 ;;
  esac
  case "$name" in
    ''|*[!0-9a-z-]*) return 1 ;;
  esac
  printf -v "$result_var" '%s' "$candidate"
}

# The generic kind of the envelope a record holds.
fm_operational_record_kind() {  # <record-path> <result-var>
  local record=${1-} result_var=${2-} record_content
  [ -n "$result_var" ] || return 2
  [ -f "$record" ] || return 1
  record_content=$(cat "$record" 2>/dev/null && printf x) || return 1
  fm_operational_generic_kind "${record_content%x}" "$result_var"
}

# A doorbell whose named record exists and holds a current generic envelope.
fm_operational_doorbell_record_kind() {  # <message> <result-var>
  local named_record
  fm_operational_doorbell_path "${1-}" named_record || return 1
  fm_operational_record_kind "$named_record" "${2-}"
}

# The record must sit in that home's own inbox.
fm_operational_record_in_home() {  # <record-path> <state-dir>
  local named_record=$1 state=$2 want have
  [ -n "$state" ] || return 2
  [ ! -L "$state/$FM_OPERATIONAL_RECORD_DIRNAME" ] || return 1
  want=$(cd -P "$state/$FM_OPERATIONAL_RECORD_DIRNAME" 2>/dev/null && pwd -P) || return 1
  have=$(cd -P "${named_record%/*}" 2>/dev/null && pwd -P) || return 1
  [ "$want" = "$have" ] && [ -f "$named_record" ] && [ ! -L "$named_record" ]
}

fm_operational_doorbell_kind() {  # <message> <state-dir> <result-var>
  local named_record
  fm_operational_doorbell_path "${1-}" named_record || return 1
  fm_operational_record_in_home "$named_record" "${2-}" || return 1
  fm_operational_record_kind "$named_record" "${3-}"
}

fm_operational_open() {  # <record-path> <state-dir>
  local record=$1 state=$2 named_record input kind body ref_line ref_task key data
  fm_operational_doorbell_path "${FM_OPERATIONAL_DOORBELL_PREFIX}${record}${FM_OPERATIONAL_DOORBELL_SUFFIX}" named_record ||
    return 1
  fm_operational_record_in_home "$named_record" "$state" || return 1
  input=$(cat "$named_record" 2>/dev/null && printf x) || return 1
  fm_operational_generic_kind "${input%x}" kind || return 1
  fm_operational_input_body "${input%x}" body || return 1
  case "$named_record" in
    *-launch-ref.msg)
      [ "$kind" = launch-brief ] || return 1
      ref_line=${body%%$'\n'*}
      case "$ref_line" in "$FM_OPERATIONAL_LAUNCH_REF "*) ;; *) return 1 ;; esac
      ref_line=${ref_line#* }
      ref_task=${ref_line%% *}
      key=${ref_line#* }
      [ -n "${FM_TASK_ID:-}" ] && [ "$ref_task" = "$FM_TASK_ID" ] || return 1
      data=$(fm_operational_home_path data) || return 1
      python3 "${BASH_SOURCE[0]%/*}/fm-launch-brief.py" open "$state" "$data" "$ref_task" "$key"
      ;;
    *) printf '%s' "$body" ;;
  esac
}

fm_operational_home_path() {  # state | data
  local root
  case "$1" in
    state) if [ -n "${FM_STATE_OVERRIDE:-}" ]; then printf '%s' "$FM_STATE_OVERRIDE"; return; fi ;;
    data) if [ -n "${FM_DATA_OVERRIDE:-}" ]; then printf '%s' "$FM_DATA_OVERRIDE"; return; fi ;;
  esac
  root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd) || return 1
  printf '%s/%s' "${FM_HOME:-${FM_ROOT_OVERRIDE:-$root}}" "$1"
}

fm_operational_read_stdin() {  # <result-var>
  local result_var=${1-} value
  [ -n "$result_var" ] || return 2
  value=$(cat; printf x)
  value=${value%x}
  printf -v "$result_var" '%s' "$value"
}

fm_operational_usage() {
  cat <<'EOF'
Usage:
  bin/fm-operational-input.sh encode <kind>  # body on stdin
  bin/fm-operational-input.sh kind           # current input on stdin
  bin/fm-operational-input.sh classify       # current or legacy input on stdin
  bin/fm-operational-input.sh body           # current input on stdin
  bin/fm-operational-input.sh record <kind>  # body on stdin; prints the doorbell
  bin/fm-operational-input.sh launch-record <task> <key>  # prints the reference doorbell
  bin/fm-operational-input.sh doorbell-kind  # doorbell on stdin; record's kind
  bin/fm-operational-input.sh open <path>    # this home's record; prints its body

Current construction kinds:
  session-start watcher turn-end-guard away-supervisor from-firstmate launch-brief
  branch-outcome

The from-firstmate kind uses its established live-charter-compatible carrier.
A record-backed doorbell counts as operational input only when the record it
names holds a current generic envelope; `open` also requires that record to be
in this home's own state/operational-inbox. A launch reference also requires
the receiving FM_TASK_ID and the immutable brief under that task's data root.
EOF
}

fm_operational_main() {
  local command=${1-} argument=${2-} input output state key
  case "$command" in
    -h|--help|help)
      fm_operational_usage
      ;;
    encode)
      [ "$#" -eq 2 ] || return 2
      fm_operational_read_stdin input || return 2
      fm_operational_input_construct "$argument" "$input" output || return 2
      printf '%s' "$output"
      ;;
    kind)
      [ "$#" -eq 1 ] || return 2
      fm_operational_read_stdin input || return 2
      fm_operational_input_kind "$input" output || return 1
      printf '%s\n' "$output"
      ;;
    classify)
      [ "$#" -eq 1 ] || return 2
      fm_operational_read_stdin input || return 2
      fm_operational_input_classify "$input" output || return 1
      printf '%s\n' "$output"
      ;;
    body)
      [ "$#" -eq 1 ] || return 2
      fm_operational_read_stdin input || return 2
      fm_operational_input_body "$input" output || return 1
      printf '%s' "$output"
      ;;
    record)
      [ "$#" -eq 2 ] || return 2
      fm_operational_read_stdin input || return 2
      state=$(fm_operational_home_path state) || return 1
      fm_operational_record_write "$state" "$argument" "$input" output || return
      printf '%s\n' "$output"
      ;;
    launch-record)
      [ "$#" -eq 3 ] || return 2
      key=$3
      local LC_ALL=C
      case "$argument" in ''|.*|*[!A-Za-z0-9._-]*) return 2 ;; esac
      case "$key" in ''|*[!0-9a-f]*) return 2 ;; esac
      [ "${#key}" -eq 64 ] || return 2
      state=$(fm_operational_home_path state) || return 1
      fm_operational_record_write "$state" launch-brief "$FM_OPERATIONAL_LAUNCH_REF $argument $key" output launch-ref ||
        return
      printf '%s\n' "$output"
      ;;
    doorbell-kind)
      [ "$#" -eq 1 ] || return 2
      fm_operational_read_stdin input || return 2
      fm_operational_doorbell_record_kind "$input" output || return 1
      printf '%s\n' "$output"
      ;;
    open)
      [ "$#" -eq 2 ] || return 2
      state=$(fm_operational_home_path state) || return 1
      fm_operational_open "$argument" "$state"
      ;;
    *)
      fm_operational_usage >&2
      return 2
      ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  fm_operational_main "$@"
  exit $?
fi
