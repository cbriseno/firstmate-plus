#!/usr/bin/env bash
# shellcheck source=bin/fm-hook-checkout-lib.sh # A conflicted task checkout stands down first.
. "${BASH_SOURCE[0]%/*}/fm-hook-checkout-lib.sh" 2>/dev/null && fm_hook_conflicted_task_checkout && exit 0
# Primary Stop registration and existing Codex notify entry point.
# Usage: fm-primary-final.sh claude|codex [<Codex notify JSON>]
# With no JSON argument, read the hook payload from stdin.
set -u
case "${1:-}" in claude|codex) ;; *) exit 2 ;; esac
exec "${BASH_SOURCE[0]%/*}/fm-host-mirror.sh" final "$@"
