#!/usr/bin/env bash
# Shared validation and atomic metadata publication for remote secondmate routes.
# The caller holds the task metadata lock while publishing.

# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)/fm-secondmate-registry-lib.sh"

fm_remote_secondmate_route_matches() (  # <registry> <id> <host> <root> <home>
  secondmate_registry_line_for_id "$1" "$2" &&
    [ "$SECONDMATE_REGISTRY_REMOTE" = 1 ] &&
    [ "$SECONDMATE_REGISTRY_HOST" = "$3" ] &&
    { [ -z "$4" ] || [ "$SECONDMATE_REGISTRY_ROOT" = "$4" ]; } &&
    [ "$SECONDMATE_REGISTRY_HOME" = "$5" ]
)

fm_remote_secondmate_route_target() {  # <host's route block>
  local session=fm-remote pane target
  target=$(awk -F= '
    $1 == "schema" { schema = $2; schemas++ }
    $1 == "backend" { backend = $2; backends++ }
    $1 == "herdr_session" { session = $2; sessions++ }
    $1 == "target" { target = substr($0, 8); targets++ }
    END {
      if (schemas != 1 || schema != "fm-remote-secondmate-control.v1" ||
          backends != 1 || backend != "herdr" || sessions != 1 ||
          session != "fm-remote" || targets != 1) exit 1
      print target
    }
  ' <<< "$1") || return 1
  pane=${target#"$session:"}
  [ "$pane" != "$target" ] && fm_backend_endpoint_atom_valid "${pane//:/_}" || return 1
  printf '%s\n' "$target"
}

fm_remote_secondmate_route_update() (  # <meta> <key=value>...
  local meta=$1 tmp line entry key
  shift
  [ -f "$meta" ] && [ ! -L "$meta" ] || return 1
  tmp=$(mktemp "${meta%/*}/.remote-route.XXXXXX") || return 1
  trap 'rm -f -- "$tmp"' EXIT
  {
    # Keep any trailing pr= identity block in its original position.
    printf '%s\n' "$@" || return 1
    while IFS= read -r line || [ -n "$line" ]; do
      key=${line%%=*}
      for entry in "$@"; do
        [ "$key" != "${entry%%=*}" ] || continue 2
      done
      printf '%s\n' "$line" || return 1
    done < "$meta"
  } > "$tmp" && mv -f -- "$tmp" "$meta"
)
