# shellcheck shell=bash
# The effective crew dispatch matrix for a brief's pilot arm.
# Usage: . bin/fm-dispatch-matrix-lib.sh
#   fm_brief_dispatch_arm <brief>          the brief's "Dispatch arm:" value, or empty
#   fm_dispatch_matrix <config-dir> [arm]  effective matrix JSON on stdout; nonzero
#                                          with the reason on stderr when invalid
# bin/fm-pilot.py owns provider tiers, arms and their expansion; a matrix that
# declares none of them is printed unchanged, so consumers read it exactly as
# they read config/crew-dispatch.json before. That passthrough needs only bash
# and jq, the tools every consumer already requires: a malformed or legacy
# matrix reaches the consumer's own validation and error messages untouched.

_FM_DISPATCH_MATRIX_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

fm_brief_dispatch_arm() {
  local line
  [ -f "$1" ] && [ -r "$1" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      'Dispatch arm:'*) line=${line#Dispatch arm:}; printf '%s\n' "${line#"${line%%[! ]*}"}"; return 0 ;;
    esac
  done < "$1"
}

fm_dispatch_matrix() {
  local file=$1/crew-dispatch.json text=''
  case "${2:-}" in
    ''|control)
      if ! jq -e 'type == "object" and (has("providers") or has("tiers") or has("pilot"))' "$file" >/dev/null 2>&1; then
        [ -r "$file" ] || return 1
        IFS= read -r -d '' text < "$file" || true
        printf '%s' "$text"
        return 0
      fi ;;
  esac
  FM_CONFIG_OVERRIDE=$1 python3 -I "$_FM_DISPATCH_MATRIX_DIR/fm-pilot.py" matrix --arm "${2:-}"
}
