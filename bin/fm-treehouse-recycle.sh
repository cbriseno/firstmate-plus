#!/usr/bin/env bash
# Return one clean, unclaimed idle Treehouse slot whose HEAD is saved by a ref.
# Usage: FM_HOME=<home> fm-treehouse-recycle.sh <project> <state-dir>
# Explicit maintenance only. Caller holds the shared project lock and has
# stopped concurrent pool acquisition. Exit 1 if no slot can be proved safe.
set -u
project=$1
state=$2
script_dir=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=bin/fm-wake-lib.sh
. "$script_dir/fm-wake-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$script_dir/fm-backend.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$script_dir/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-treehouse-reuse-lib.sh
. "$script_dir/fm-treehouse-reuse-lib.sh"

rows=$(fm_treehouse_inventory "$project") || exit 1
while IFS=$'\x1f' read -r slot name status activity; do
  [ "$status" = available ] && [ -z "$activity" ] || continue
  fm_treehouse_reuse_check "$project" "$slot" "$state" || continue
  current=$(fm_treehouse_inventory "$project") || exit 1
  expected=$(printf '%s\x1f%s\x1favailable\x1f' "$slot" "$name")
  printf '%s\n' "$current" | grep -Fxq -- "$expected" || continue
  fm_treehouse_reuse_check "$project" "$slot" "$state" || continue
  (cd "$project" && treehouse return "$slot" </dev/null >/dev/null) || continue
  printf 'Recycled idle Treehouse slot %s; its commit remains referenced.\n' "$slot" >&2
  exit 0
done <<< "$rows"
exit 1
