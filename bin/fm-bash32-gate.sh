#!/usr/bin/env bash
# fm-bash32-gate.sh - the single owner of "run Firstmate the way a stock Mac does".
#
# Usage:
#   fm-bash32-gate.sh bash-path          print the Bash 3.2.x to use (exit 2 if none)
#   fm-bash32-gate.sh build              build Bash 3.2.57 into the cache (needs cc, make, yacc, curl)
#   fm-bash32-gate.sh env <dir>          create and print a PATH directory with Bash 3.2
#                                        and stock macOS tools or Linux fixtures
#   fm-bash32-gate.sh run [--root <checkout>] [test.sh ...]
#                                        run the critical-path tests (default list below) under it
#
# Manual procedure this automates (a Mac developer's): use /bin/bash 3.2.57 and the BSD tools,
# then run startup, worker spawn with startup dialogs, and the watcher/hooks tests.
# A Bash 4+ feature (declare -A, mapfile, ${v^^}...) or a GNU-only option on the common path
# fails the run; that is the point.
#
# Bash 3.2: FM_BASH32 names a binary; on macOS /bin/bash is used; elsewhere the cached build at
# ${FM_BASH32_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/firstmate/bash-3.2.57}/bash, made once by `build`,
# then the shared cache; `build` makes nothing while any of these is a Bash 3.2.
# GNU-only behaviour refused by the tool wrappers: sed -i without a suffix argument, date -d/--date
# and %N, grep -P, find -printf, head -n with a negative count. The date fixture accepts
# BSD -r seconds. Tools not shipped on macOS are hidden: timeout, nproc, free,
# setsid, flock, tac, shuf, sha256sum,
# md5sum, xdg-open (Firstmate has fallbacks for each).
# shellcheck disable=SC2016  # wrapper snippets are written verbatim into scripts
set -eu

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
CRITICAL_TESTS="tests/fm-startup-dialogs.test.sh tests/fm-spawn-batch.test.sh tests/fm-capacity.test.sh tests/fm-wake-drain-unread-status.test.sh tests/fm-watch-recovery-loop.test.sh tests/fm-arm-pretool-check.test.sh tests/fm-overseer-primary.test.sh"
SOURCE_URL=https://ftp.gnu.org/gnu/bash
SOURCE_SHA256=26c99025b59e30779300b68adb764f824974d267a4d7cc1b347d14a2393f9fb4

shared_cache_dir() { printf '%s\n' "${XDG_CACHE_HOME:-$HOME/.cache}/firstmate/bash-3.2.57"; }
cache_dir() { printf '%s\n' "${FM_BASH32_CACHE:-$(shared_cache_dir)}"; }

is_bash32() { [ -x "$1" ] && case "$("$1" -c 'echo "$BASH_VERSION"' 2>/dev/null)" in 3.2.*) true ;; *) false ;; esac; }

bash_path() {
  local c
  for c in "${FM_BASH32:-}" /bin/bash "$(cache_dir)/bash" "$(shared_cache_dir)/bash"; do
    [ -n "$c" ] && is_bash32 "$c" && { printf '%s\n' "$c"; return 0; }
  done
  echo "fm-bash32-gate: no Bash 3.2 found; set FM_BASH32 or run: bash $SELF_DIR/fm-bash32-gate.sh build" >&2
  return 2
}

build() {
  local dest work n
  # One Bash 3.2 serves every caller: reuse the one this machine already has
  # rather than downloading 58 files and compiling again (which needs bison).
  bash_path 2>/dev/null && return 0
  dest="$(cache_dir)"; work="$(mktemp -d)"
  GATE_WORK=$work; trap 'rm -rf -- "$GATE_WORK"' EXIT
  mkdir -p "$dest"
  ( cd "$work"
    curl -fsSL -o bash.tar.gz "$SOURCE_URL/bash-3.2.tar.gz"
    [ "$( (sha256sum bash.tar.gz 2>/dev/null || shasum -a 256 bash.tar.gz) | cut -d' ' -f1)" = "$SOURCE_SHA256" ] \
      || { echo 'fm-bash32-gate: source checksum mismatch' >&2; exit 1; }
    tar xzf bash.tar.gz; cd bash-3.2
    n=1; while [ "$n" -le 57 ]; do
      curl -fsSL "$SOURCE_URL/bash-3.2-patches/bash32-$(printf '%03d' "$n")" | patch -s -p0; n=$((n + 1))
    done
    ./configure >/dev/null && make YACC='bison -y' >/dev/null
    cp bash "$dest/bash" )
  is_bash32 "$dest/bash" && printf '%s\n' "$dest/bash"
}

# Wrapper for a tool: $1 dir, $2 name, $3 shell snippet that may `refuse "<why>"`; passes through otherwise.
wrapper() {
  local dir=$1 name=$2 check=$3 real
  real="$(command -v "$name")" || return 0
  cat >"$dir/$name" <<EOF
#!/bin/sh
refuse() { echo "fm-bash32-gate: GNU-only use of $name (not on macOS): \$1" >&2; exit 64; }
$check
exec "$real" "\$@"
EOF
  chmod +x "$dir/$name"
}

make_env() {
  local dir=$1 b32 name hidden kernel
  b32="$(bash_path)"
  mkdir -p "$dir"
  hidden=" timeout nproc free setsid flock tac shuf sha256sum md5sum xdg-open gtimeout bash sh0 "
  kernel=$(uname -s)
  if [ "$kernel" = Darwin ]; then local PATH="/usr/bin:/bin:/usr/sbin:/sbin:$PATH"; fi
  # Build PATH in one process. Preserve first-match precedence and paths
  # containing spaces without running ln once for every installed tool.
  python3 -B - "$dir" "$hidden" <<'PY'
import os, sys
dest, hidden = sys.argv[1:]
seen = set(hidden.split())
for directory in dict.fromkeys(os.environ['PATH'].split(os.pathsep)):
    if not directory:
        continue
    try:
        entries = os.scandir(os.path.abspath(directory))
    except (NotADirectoryError, FileNotFoundError, PermissionError):
        continue
    with entries:
        for entry in entries:
            if entry.name.startswith('.') or entry.name in seen:
                continue
            if entry.is_file() and os.access(entry.path, os.X_OK):
                path = os.path.join(dest, entry.name)
                if not os.path.exists(path):
                    os.symlink(entry.path, path)
                seen.add(entry.name)
PY
  ln -sf "$b32" "$dir/bash"
  if [ "$kernel" = Darwin ]; then printf '%s\n' "$dir"; return; fi
  for name in sed date stat grep find head; do rm -f "$dir/$name"; done
  wrapper "$dir" sed 'prev=; for a in "$@"; do
  case "$a" in --in-place*|--regexp-extended) refuse "$a" ;; -i) refuse "-i needs a suffix argument" ;; esac
  prev=$a; done'
  wrapper "$dir" date 'for a in "$@"; do case "$a" in -d|--date*|-d?*) refuse "$a" ;; *%N*) refuse "%N" ;; esac; done
  utc=
  if [ "${1:-}" = -u ]; then utc=-u; shift; fi
  if [ "${1:-}" = -r ]; then
    epoch=${2:-}
    case "${epoch#-}" in ""|*[!0-9]*) refuse "-r requires epoch seconds" ;; esac
    shift 2
    exec '"$(command -p -v date)"' ${utc:+-u} -d "@$epoch" "$@"
  fi
  [ -z "$utc" ] || set -- "$utc" "$@"'
  # BSD `stat -f FMT` is translated to GNU `-c`, so scripts written for macOS run on a Linux host.
  # `stat -c` is not refused: the repo guards it with a BSD fallback, which cannot be reproduced on Linux.
  wrapper "$dir" stat 'case "$1" in
  -f) fmt=$(printf %s "$2" | '"$(command -v sed)"' -e "s/%Lp/%a/;s/%m/%Y/;s/%z/%s/"); shift 2; exec '"$(command -v stat)"' -c "$fmt" "$@" ;;
esac'
  wrapper "$dir" grep 'for a in "$@"; do case "$a" in -P|--perl-regexp|-[a-zA-Z]*P*) refuse "$a" ;; esac; done'
  wrapper "$dir" find 'for a in "$@"; do case "$a" in -printf|-regextype) refuse "$a" ;; esac; done'
  wrapper "$dir" head 'prev=; for a in "$@"; do case "$prev$a" in -n-[0-9]*|-c-[0-9]*) refuse "negative count" ;; esac; prev=$a; done'
  printf '%s\n' "$dir"
}

run_tests() {
  local root="$SELF_DIR/.." tests="" dir b32 log rc
  while [ $# -gt 0 ]; do
    case "$1" in
      --root) root="$2"; shift 2 ;;
      *) tests="$tests $1"; shift ;;
    esac
  done
  root="$(cd "$root" && pwd -P)"
  [ -n "$tests" ] || tests="$CRITICAL_TESTS"
  GATE_DIR="$(mktemp -d)"; dir=$GATE_DIR; trap 'rm -rf -- "$GATE_DIR"' EXIT
  make_env "$dir" >/dev/null
  b32="$(bash_path)"
  # shellcheck disable=SC2016
  echo "fm-bash32-gate: $("$b32" -c 'echo "$BASH_VERSION"') on $root: $tests"
  # shellcheck disable=SC2086
  log="$dir/run.log"
  rc=0
  # shellcheck disable=SC2086,SC2016
  # The remote runner starts ordinary bash on a different PATH. Its verdict
  # cannot attest this gate's local interpreter or tool fixtures.
  ( cd "$root" && PATH="$dir" FM_TEST_BASE_PATH="$dir" FM_TEST_REMOTE=0 FM_LIVE=0 FM_TIMEOUT_MECHANISM_OVERRIDE=bash "$b32" bin/fm-test-run.sh $tests ) >"$log" 2>&1 || rc=$?
  cat "$log"
  # Bash 3.2 reports most Bash 4+ features on stderr and carries on, so a green test can hide one.
  if grep -E "(declare|local|typeset|readonly|export): -[AnglG]: invalid option|bad substitution|(mapfile|readarray|coproc): command not found" "$log" >&2; then
    echo "fm-bash32-gate: a Bash 4+ feature ran on the critical path (lines above)" >&2
    return 1
  fi
  return "$rc"
}

case "${1:-}" in
  --governor-per-suite-capability)
    # Only a direct run with this checkout's runner uses this probe.
    [ "$#" = 1 ] || exit 2
    exec bash "$SELF_DIR/fm-test-run.sh" --governor-per-suite-capability ;;
  bash-path) bash_path ;;
  build) build ;;
  env) [ -n "${2:-}" ] || { echo 'usage: env <dir>' >&2; exit 2; }; make_env "$2" ;;
  run) shift; run_tests "$@" ;;
  *) sed -n '2,24p' "${BASH_SOURCE[0]}"; exit 2 ;;
esac
