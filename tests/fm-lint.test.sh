#!/usr/bin/env bash
# Parity guard for firstmate's shell-lint definition.
#
# bin/fm-lint.sh is the single owner invoked by CI
# (.github/workflows/ci.yml) and by the pre-push gate (.no-mistakes.yaml
# commands.lint). CI and the local gate deliberately select different roots;
# bin/fm-lint.sh owns their analysis modes, memory fallback, configuration,
# and tool versions.
# Regression origin: with no commands.lint configured, the local no-mistakes
# lint step never ran the deterministic shell lint, so PRs passed local
# validation yet failed CI on info/warning findings such as SC2015, SC1007, and
# SC2034. A second axis was tool-version skew: CI's ShellCheck floated with the
# runner image and still emitted SC2015, which ShellCheck retired in 0.11.0.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

LINT="$ROOT/bin/fm-lint.sh"
# Stubbed ShellCheck calls are what most cases count; one case turns reuse on.
export FM_LINT_CACHE=0
INSTALLER="$ROOT/bin/fm-install-shellcheck.sh"
# The pinned version, read from the single source (the one owner itself).
REQUIRED=$("$LINT" --required-version)

# Official GitHub release asset sha256 values for shellcheck v0.11.0 .tar.xz
# archives (https://github.com/koalaman/shellcheck/releases/tag/v0.11.0). Tests
# compare installer behavior against these published digests, not script source.
SHELLCHECK_SHA_LINUX_X86_64=8c3be12b05d5c177a04c29e3c78ce89ac86f1595681cab149b65b97c4e227198
SHELLCHECK_SHA_LINUX_AARCH64=12b331c1d2db6b9eb13cfca64306b1b157a86eb69db83023e261eaa7e7c14588
SHELLCHECK_SHA_DARWIN_X86_64=3c89db4edcab7cf1c27bff178882e0f6f27f7afdf54e859fa041fca10febe4c6
SHELLCHECK_SHA_DARWIN_AARCH64=56affdd8de5527894dca6dc3d7e0a99a873b0f004d7aabc30ae407d3f48b0a79

# fm_install_stub_uname <fakebin>: uname -s / uname -m from FM_TEST_UNAME_S/M.
fm_install_stub_uname() {
  local fakebin=$1
  cat > "$fakebin/uname" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  -s) printf '%s\n' "${FM_TEST_UNAME_S:-Linux}" ;;
  -m) printf '%s\n' "${FM_TEST_UNAME_M:-x86_64}" ;;
  *) printf '%s\n' "${FM_TEST_UNAME_S:-Linux}" ;;
esac
SH
  chmod +x "$fakebin/uname"
}

# fm_install_stub_curl <fakebin>: log the URL, fail CURL_FAIL_UNTIL times, then
# write an empty file at -o. CURL_COUNT and CURL_URL_LOG are paths the stub
# updates when invoked.
fm_install_stub_curl() {
  local fakebin=$1
  cat > "$fakebin/curl" <<'SH'
#!/usr/bin/env bash
count=0
[ ! -f "${CURL_COUNT:-}" ] || count=$(cat "$CURL_COUNT")
count=$((count + 1))
[ -z "${CURL_COUNT:-}" ] || printf '%s\n' "$count" > "$CURL_COUNT"
url=
out=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o)
      out=$2
      shift 2
      ;;
    -*)
      shift
      ;;
    *)
      url=$1
      shift
      ;;
  esac
done
[ -z "${CURL_URL_LOG:-}" ] || printf '%s\n' "$url" >> "$CURL_URL_LOG"
fail_until=${CURL_FAIL_UNTIL:-0}
[ "$count" -gt "$fail_until" ] || exit 22
: > "$out"
exit 0
SH
  chmod +x "$fakebin/curl"
}

# fm_install_stub_hasher <fakebin> <name>: sha256sum or shasum stub that prints
# SHA256_STUB_HASH and records the invocation on HASHER_LOG. shasum requires -a 256.
fm_install_stub_hasher() {
  local fakebin=$1 name=$2
  cat > "$fakebin/$name" <<'SH'
#!/usr/bin/env bash
self=${0##*/}
if [ -n "${HASHER_LOG:-}" ]; then
  printf '%s\n' "$self $*" >> "$HASHER_LOG"
fi
file=$1
if [ "$self" = shasum ]; then
  algo=
  file=
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -a)
        algo=$2
        shift 2
        ;;
      *)
        file=$1
        shift
        ;;
    esac
  done
  [ "$algo" = 256 ] || exit 1
fi
printf '%s  %s\n' "${SHA256_STUB_HASH:?}" "$file"
SH
  chmod +x "$fakebin/$name"
}

fm_install_stub_tar_shellcheck() {
  local fakebin=$1
  cat > "$fakebin/tar" <<'SH'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do
  if [ "$1" = "-C" ]; then
    mkdir -p "$2/shellcheck-v0.11.0"
    cat > "$2/shellcheck-v0.11.0/shellcheck" <<'EOF'
#!/usr/bin/env bash
printf 'ShellCheck - shell script analysis tool\nversion: 0.11.0\n'
EOF
    chmod +x "$2/shellcheck-v0.11.0/shellcheck"
    exit 0
  fi
  shift
done
exit 2
SH
  chmod +x "$fakebin/tar"
}

fm_install_stub_sleep() {
  local fakebin=$1
  cat > "$fakebin/sleep" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fakebin/sleep"
}

# True only when the resolved shellcheck is exactly the pinned version, so the
# lint-running tests below match what CI enforces instead of a runner default.
pinned_ready() {
  command -v shellcheck >/dev/null 2>&1 || return 1
  [ "$(shellcheck --version | awk '/^version:/ {print $2; exit}')" = "$REQUIRED" ]
}

test_help_reports_the_complete_interface() {
  local help
  help=$("$LINT" --help) || fail "fm-lint.sh --help failed"
  assert_contains "$help" "--telemetry" "fm-lint.sh --help omitted --telemetry"
  assert_contains "$help" "--required-version" "fm-lint.sh --help omitted --required-version"
  assert_contains "$help" "--list-files" "fm-lint.sh --help omitted --list-files"
  assert_contains "$help" "--help" "fm-lint.sh --help omitted --help"
  assert_contains "$help" "--fast" "fm-lint.sh --help omitted --fast"
  assert_contains "$help" "SC1091" "fm-lint.sh --help omitted the local SC1091 exclusion"
  assert_contains "$help" "SC2034" "fm-lint.sh --help omitted the local SC2034 exclusion"
  assert_contains "$help" "SC2153" "fm-lint.sh --help omitted the local SC2153 exclusion"
  assert_contains "$help" "SC2329" "fm-lint.sh --help omitted the local SC2329 exclusion"
  pass "fm-lint.sh --help reports the complete executable interface"
}

test_list_files_reports_the_shell_inventory() {
  local listed expected
  # CI=true forces the full canonical set regardless of the ambient branch or
  # working-tree diff a local test run happens to have, so this stays a pure
  # inventory check independent of fm-lint.sh's own changed-file mode below.
  listed=$(CI=true "$LINT" --list-files)
  expected=$(find bin bin/backends tests -maxdepth 1 -type f -name '*.sh' -print | LC_ALL=C sort)
  [ "$(printf '%s\n' "$listed" | LC_ALL=C sort)" = "$expected" ] \
    || fail "fm-lint.sh --list-files did not return the complete shell inventory"
  pass "fm-lint.sh --list-files reports the complete shell inventory"
}

test_canonical_partitions_preserve_full_lint() {
  local tmp fakebin all part selected log flags mode rc option invocation_count root_count
  tmp=$(fm_test_tmproot fm-lint-partitions)
  fakebin="$tmp/bin"
  mkdir -p "$fakebin"
  all=$(CI=true "$LINT" --list-files | LC_ALL=C sort)
  : > "$tmp/union"
  for part in 1of2 2of2; do
    selected=$(CI=false GITHUB_ACTIONS=false "$LINT" --partition "$part" --list-files) \
      || fail "partition $part must select full canonical roots even on a local branch"
    [ -n "$selected" ] || fail "empty lint partition $part"
    printf '%s\n' "$selected" >> "$tmp/union"
    [ "$selected" = "$("$LINT" --partition "$part" --list-files)" ] \
      || fail "partition $part is nondeterministic"
    log="$tmp/$part.roots"
    flags="$tmp/$part.flags"
    mode="$tmp/$part.mode"
    fm_lint_stub_shellcheck "$fakebin" "$log"
    PATH="$fakebin:$PATH" FM_TEST_FLAG_LOG="$flags" FM_TEST_MODE_LOG="$mode" \
      "$LINT" --partition "$part" > "$tmp/$part.out" 2>&1 \
      || fail "canonical partition $part failed: $(cat "$tmp/$part.out")"
    [ "$(LC_ALL=C sort "$log")" = "$(printf '%s\n' "$selected" | LC_ALL=C sort)" ] \
      || fail "partition $part executed a different root set than it listed"
    [ "$(LC_ALL=C sort -u "$flags")" = "$(printf 'exclude=none\nexternal-sources=yes')" ] \
      || fail "partition $part weakened source-aware analysis"
    [ "$(LC_ALL=C sort -u "$mode")" = on ] || fail "partition $part disabled full analysis"
    root_count=$(printf '%s\n' "$selected" | grep -c .)
    invocation_count=$(grep -c '^external-sources=' "$flags" || true)
    [ "$invocation_count" -eq "$root_count" ] \
      || fail "partition $part used $invocation_count ShellCheck calls for $root_count roots"
    [ "$(grep -c '^fm-lint: begin ' "$tmp/$part.out" || true)" -eq "$root_count" ] \
      || fail "partition $part did not stream a begin record per root"
    [ "$(grep -c '^fm-lint: end ' "$tmp/$part.out" || true)" -eq "$root_count" ] \
      || fail "partition $part did not stream an end record per root"
  done
  [ "$(LC_ALL=C sort "$tmp/union")" = "$all" ] || fail "lint partitions lose or duplicate canonical roots"
  for option in 0of2 3of2 1of3; do
    rc=0
    "$LINT" --partition "$option" --list-files > "$tmp/refused" 2>&1 || rc=$?
    [ "$rc" = 2 ] || fail "invalid partition $option was not refused"
  done
  rc=0
  "$LINT" --partition 1of2 --fast > "$tmp/refused" 2>&1 || rc=$?
  [ "$rc" = 2 ] || fail "partition accepted --fast"
  rc=0
  "$LINT" --partition 1of2 bin/fm-lint.sh > "$tmp/refused" 2>&1 || rc=$?
  [ "$rc" = 2 ] || fail "partition accepted an explicit subset"
  pass "two canonical lint partitions preserve complete source-aware coverage and reject weakened modes"
}

# fm_lint_stub_git <fakebin-dir>: install a git stub for the changed-file mode
# tests below. Its answers are driven by env vars the caller sets before
# invoking fm-lint.sh, so those tests can steer git state without depending on
# this worktree's actual branch, remotes, or history:
#   FM_TEST_GIT_INSIDE_WORKTREE  1 (default) or 0
#   FM_TEST_GIT_BRANCH           branch name for `rev-parse --abbrev-ref HEAD`
#   FM_TEST_GIT_HAS_ORIGIN_MAIN  1 (default) or 0
#   FM_TEST_GIT_HAS_MAIN         1 (default) or 0
#   FM_TEST_GIT_MERGE_BASE_OK    1 (default) or 0
#   FM_TEST_GIT_MERGE_BASE       merge-base value to print when OK
#   FM_TEST_GIT_DIFF_FILE        path to a file of NUL-separated changed paths
fm_lint_stub_git() {
  local fakebin=$1
  cat > "$fakebin/git" <<'SH'
#!/usr/bin/env bash
case "$*" in
  "rev-parse --is-inside-work-tree")
    [ "${FM_TEST_GIT_INSIDE_WORKTREE:-1}" = 1 ] || exit 1
    printf 'true\n'
    exit 0
    ;;
  "rev-parse --abbrev-ref HEAD")
    printf '%s\n' "${FM_TEST_GIT_BRANCH:-feature}"
    exit 0
    ;;
  "rev-parse --verify -q origin/main")
    [ "${FM_TEST_GIT_HAS_ORIGIN_MAIN:-1}" = 1 ] && exit 0 || exit 1
    ;;
  "rev-parse --verify -q main")
    [ "${FM_TEST_GIT_HAS_MAIN:-1}" = 1 ] && exit 0 || exit 1
    ;;
  "merge-base "*)
    if [ "${FM_TEST_GIT_MERGE_BASE_OK:-1}" = 1 ]; then
      printf '%s\n' "${FM_TEST_GIT_MERGE_BASE:-fakebase123}"
      exit 0
    fi
    exit 1
    ;;
  "diff --name-only --diff-filter=ACMR -z "*)
    if [ -n "${FM_TEST_GIT_DIFF_FILE:-}" ] && [ -f "$FM_TEST_GIT_DIFF_FILE" ]; then
      cat "$FM_TEST_GIT_DIFF_FILE"
    fi
    exit 0
    ;;
  *)
    exit 1
    ;;
esac
SH
  chmod +x "$fakebin/git"
}

# fm_lint_write_diff_file <file> <path>...: writes NUL-separated changed paths
# in the shape `git diff --name-only -z` produces, for FM_TEST_GIT_DIFF_FILE.
fm_lint_write_diff_file() {
  local file=$1
  shift
  printf '%s\0' "$@" > "$file"
}

# fm_lint_stub_shellcheck <fakebin-dir> <log-file>: install a ShellCheck stub
# that answers --version with the pinned version and otherwise logs the file
# roots it was asked to check (one per line) instead of actually analyzing
# them, so changed-file mode tests can assert exactly which files fm-lint.sh
# selected without depending on real ShellCheck findings. When
# FM_TEST_MODE_LOG is set, it records the effective analysis mode, treating
# ShellCheck's default as full analysis. When FM_TEST_FLAG_LOG is set, it
# records whether --external-sources was passed and the --exclude value.
fm_lint_stub_shellcheck() {
  local fakebin=$1 log=$2
  : > "$log"
  cat > "$fakebin/shellcheck" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = --version ]; then
  printf 'ShellCheck - shell script analysis tool\nversion: 0.11.0\n'
  exit 0
fi
mode=on
follow=no
exclude=none
while [ "\$#" -gt 0 ] && [ "\$1" != -- ]; do
  case "\$1" in
    --extended-analysis=false) mode=off ;;
    --external-sources) follow=yes ;;
    --exclude=*) exclude=\${1#--exclude=} ;;
    --exclude)
      shift
      exclude=\${1:-none}
      ;;
  esac
  shift
done
if [ -n "\${FM_TEST_MODE_LOG:-}" ]; then
  printf '%s\n' "\$mode" >> "\$FM_TEST_MODE_LOG"
fi
if [ -n "\${FM_TEST_FLAG_LOG:-}" ]; then
  printf 'external-sources=%s\nexclude=%s\n' "\$follow" "\$exclude" >> "\$FM_TEST_FLAG_LOG"
fi
[ "\$#" -eq 0 ] || shift
printf '%s\n' "\$@" >> "$log"
if [ -n "\${FM_TEST_FINDING:-}" ]; then
  printf '%s\n' "\$FM_TEST_FINDING"
  exit 1
fi
exit 0
SH
  chmod +x "$fakebin/shellcheck"
}

# fm_lint_bounds_supported: the platform pair the bounded per-root envelope
# needs - a watchdog mechanism and an enforceable address-space limit. macOS
# rejects ulimit -v, so bounded-mode tests run there only when this is true.
fm_lint_bounds_supported() {
  [ -r "$ROOT/bin/fm-timeout-lib.sh" ] || return 1
  ( ulimit -v 65536 ) 2>/dev/null || return 1
  command -v perl >/dev/null 2>&1 \
    || command -v timeout >/dev/null 2>&1 \
    || command -v gtimeout >/dev/null 2>&1 || return 1
  return 0
}

# fm_lint_stub_reactive_shellcheck <fakebin-dir>: a ShellCheck stub whose
# behavior is steered by the basename of the root it is asked to analyze, so
# bounded-execution tests can mix a hang, a memory-limit death, and clean
# roots in one run. A *blocker* root spawns a tracked child (pid written to
# FM_TEST_CHILD_PID), records its own pid on FM_TEST_STUB_PID, and then blocks;
# a *hoarder* root runs a perl allocator that grows to 512 MiB and fails only
# when perl itself reports that the allocation was refused, forwarding perl's
# own error and exiting with GHC's heap-exhaustion status 251, as ShellCheck
# does when its runtime is refused memory; an allocation that succeeds falls
# through like any other root.
# Anything else records its path on FM_TEST_STUB_LOG and exits cleanly.
fm_lint_stub_reactive_shellcheck() {
  local fakebin=$1
  cat > "$fakebin/shellcheck" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
  printf 'ShellCheck - shell script analysis tool\nversion: 0.11.0\n'
  exit 0
fi
target=${!#}
case "$target" in
  *blocker*)
    sleep "${FM_TEST_BLOCK_SECS:-300}" &
    printf '%s\n' "$!" > "${FM_TEST_CHILD_PID:-/dev/null}"
    printf '%s\n' "$$" > "${FM_TEST_STUB_PID:-/dev/null}"
    exec sleep "${FM_TEST_BLOCK_SECS:-300}"
    ;;
  *hoarder*)
    alloc_rc=0
    alloc_err=$(perl -e 'my $s = ""; for (1..512) { $s .= "x" x 1048576 }' 2>&1 >/dev/null) \
      || alloc_rc=$?
    if [ "$alloc_rc" -ne 0 ]; then
      printf '%s\n' "$alloc_err" >&2
      case "$alloc_err" in
        *"Out of memory"*) exit 251 ;;
      esac
      exit "$alloc_rc"
    fi
    ;;
  *oom-exit1*)
    printf 'shellcheck: malloc: resource exhausted (out of memory)\n' >&2
    exit 1
    ;;
  *oom-commit*)
    printf 'shellcheck: Unable to commit 1048576 bytes of memory\nshellcheck: Exiting. The system might be out of memory.\n' >&2
    exit 1
    ;;
  *oom-heap*)
    printf 'shellcheck: Heap exhausted;\n' >&2
    exit 251
    ;;
  *oom-kill*)
    printf 'shellcheck: out of memory (requested 1048576 bytes)\n' >&2
    kill -KILL "$$"
    ;;
  *oom-text-findings*)
    printf '\nIn %s line 2:\nshellcheck: out of memory $x\n                          ^-- SC2086 (info): Double quote to prevent globbing and word splitting.\n' "$target"
    exit 1
    ;;
esac
printf '%s\n' "$target" >> "${FM_TEST_STUB_LOG:-/dev/null}"
exit 0
SH
  chmod +x "$fakebin/shellcheck"
}

test_fast_mode_disables_extended_analysis() {
  local tmp fakebin log mode_log telemetry fixture out
  tmp=$(fm_test_tmproot fm-lint-fast-mode)
  fakebin=$(fm_fakebin "$tmp")
  fixture="$tmp/fixture.sh"
  log="$tmp/shellcheck.log"
  mode_log="$tmp/mode.log"
  telemetry="$tmp/telemetry.tsv"
  cat > "$fixture" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${1:-ok}"
SH
  chmod +x "$fixture"
  fm_lint_stub_shellcheck "$fakebin" "$log"

  out=$(PATH="$fakebin:$PATH" GITHUB_ACTIONS='' CI='' FM_LINT_JOBS=1 \
    FM_TEST_MODE_LOG="$mode_log" "$LINT" --fast --telemetry "$telemetry" "$fixture" 2>&1) \
    || fail "fast lint mode failed"$'\n'"$out"
  [ "$(cat "$mode_log")" = off ] \
    || fail "fast lint mode did not disable extended analysis"
  [ "$(cat "$log")" = "$fixture" ] \
    || fail "fast lint mode did not lint the requested root"
  assert_grep $'analysis_mode\tfast' "$telemetry" "telemetry did not record fast analysis mode"
  pass "fm-lint.sh --fast disables ShellCheck extended analysis"
}

test_clean_result_is_reused_until_its_inputs_change() {
  local tmp fakebin log fixture lib cache out
  tmp=$(fm_test_tmproot fm-lint-clean-reuse)
  fakebin=$(fm_fakebin "$tmp")
  fixture="$tmp/fixture.sh"
  lib="$tmp/lib.sh"
  log="$tmp/shellcheck.log"
  cache="$tmp/cache"
  printf '%s\n' 'helper() { printf "%s\n" one; }' > "$lib"
  cat > "$fixture" <<SH
#!/usr/bin/env bash
# shellcheck source=$lib
. "\${LIB_DIR:?}/lib.sh"
helper
SH
  fm_lint_stub_shellcheck "$fakebin" "$log"
  # The stub analyzer holds no memory, so these runs need not queue on the host lock.
  reuse_lint() {
    PATH="$fakebin:$PATH" GITHUB_ACTIONS='' CI='' FM_LINT_JOBS=1 FM_LINT_SKIP_HOST_LOCK=1 \
      FM_LINT_CACHE="${REUSE:-1}" FM_LINT_CACHE_DIR="$cache" "$LINT" "$@" "$fixture" 2>&1
  }
  analyzed() { grep -c . "$log" || true; }
  out=$(FM_TEST_FINDING="$fixture:1: finding" reuse_lint --fast) && fail "the stubbed finding passed"
  out=$(reuse_lint --fast) || fail "first clean lint failed"$'\n'"$out"
  [ "$(analyzed)" -eq 2 ] || fail "a root with findings was reused: $(cat "$log")"
  out=$(reuse_lint --fast --telemetry "$tmp/t.tsv") || fail "repeated lint failed"$'\n'"$out"
  [ "$(analyzed)" -eq 2 ] || fail "an unchanged clean root was analyzed again"
  assert_grep $'\tcached\t' "$tmp/t.roots.tsv" "the roots log did not name the reused result"
  # With nothing to analyze, the lint does not queue on the host lock at all.
  out=$(PATH="$fakebin:$PATH" GITHUB_ACTIONS='' CI='' FM_LINT_JOBS=1 FM_LINT_CACHE=1 FM_LINT_CACHE_DIR="$cache" \
    timeout 120 "$LINT" --fast "$fixture" 2>&1) || fail "a fully reused lint failed or waited"$'\n'"$out"
  assert_contains "$out" 'not waiting for the host ShellCheck lock' 'a fully reused lint queued on the host lock'
  [ "$(analyzed)" -eq 2 ] || fail "a fully reused lint analyzed a root"
  out=$(reuse_lint) || fail "lint with other arguments failed"$'\n'"$out"
  [ "$(analyzed)" -eq 3 ] || fail "a result was reused under other ShellCheck arguments"
  printf '%s\n' 'helper() { printf "%s\n" two; }' > "$lib"
  out=$(reuse_lint --fast) || fail "lint after a source change failed"$'\n'"$out"
  [ "$(analyzed)" -eq 4 ] || fail "a changed sourced file did not reanalyze its root"
  printf '#!/usr/bin/env bash\nhelper\n' >> "$fakebin/shellcheck"
  out=$(reuse_lint --fast) || fail "lint with another analyzer failed"$'\n'"$out"
  [ "$(analyzed)" -eq 5 ] || fail "a result was reused under another analyzer binary"
  out=$(REUSE=0 reuse_lint --fast) || fail "lint without reuse failed"$'\n'"$out"
  [ "$(analyzed)" -eq 6 ] || fail "FM_LINT_CACHE=0 still reused a result"
  pass "fm-lint.sh reuses a clean root only for the same analyzer, arguments and source bytes"
}

test_ci_defaults_to_full_analysis() {
  local tmp fakebin log mode_log fixture out
  tmp=$(fm_test_tmproot fm-lint-ci-analysis)
  fakebin=$(fm_fakebin "$tmp")
  fixture="$tmp/fixture.sh"
  log="$tmp/shellcheck.log"
  mode_log="$tmp/mode.log"
  cat > "$fixture" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${1:-ok}"
SH
  chmod +x "$fixture"
  fm_lint_stub_shellcheck "$fakebin" "$log"

  out=$(PATH="$fakebin:$PATH" CI=true GITHUB_ACTIONS=true FM_LINT_FAST=1 FM_LINT_JOBS=1 \
    FM_TEST_MODE_LOG="$mode_log" "$LINT" "$fixture" 2>&1) \
    || fail "CI full lint mode failed"$'\n'"$out"
  [ "$(cat "$mode_log")" = on ] \
    || fail "CI default did not keep full ShellCheck analysis"
  pass "fm-lint.sh keeps full ShellCheck analysis by default in CI"
}

test_ci_rejects_explicit_fast_mode() {
  local tmp fakebin log fixture out rc
  tmp=$(fm_test_tmproot fm-lint-ci-reject-fast)
  fakebin=$(fm_fakebin "$tmp")
  fixture="$tmp/fixture.sh"
  log="$tmp/shellcheck.log"
  cat > "$fixture" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${1:-ok}"
SH
  chmod +x "$fixture"
  fm_lint_stub_shellcheck "$fakebin" "$log"

  rc=0
  out=$(PATH="$fakebin:$PATH" CI=true GITHUB_ACTIONS=true FM_LINT_JOBS=1 \
    "$LINT" --fast "$fixture" 2>&1) || rc=$?
  [ "$rc" -eq 2 ] \
    || fail "CI accepted explicit fast lint mode (exit $rc)"$'\n'"$out"
  assert_contains "$out" "--fast is local-only" \
    "CI fast-mode rejection did not explain the policy"
  [ ! -s "$log" ] || fail "CI invoked ShellCheck after rejecting fast mode"
  pass "fm-lint.sh rejects explicit --fast mode in CI"
}

# A configured remote test host lints a copy of the checkout. Its findings are
# the verdict, and an unreachable host lints here. The fake ssh runs the
# "remote" side on this machine under its own HOME.
test_remote_test_host_lints_and_falls_back() {
  if ! pinned_ready; then
    pass "SKIP (ShellCheck $REQUIRED not resolved): remote lint"
    return
  fi
  local tmp repo out err rc
  tmp=$(fm_test_tmproot fm-lint-remote)
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests" "$tmp/remote-home" "$tmp/config" "$tmp/fakebin"
  cp "$ROOT/bin/fm-lint.sh" "$ROOT/bin/fm-test-remote.sh" "$ROOT/bin/fm-timeout-lib.sh" "$ROOT/bin/fm-diag.sh" \
    "$ROOT/bin/fm-governor.py" "$ROOT/bin/fm_governor.py" "$ROOT/bin/fm_owned_wait.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  # The unquoted $1 is the finding both lint runs must report.
  # shellcheck disable=SC2016
  printf '#!/usr/bin/env bash\necho $1\n' > "$repo/demo.sh"
  if ! git -C "$repo" init -q || ! git -C "$repo" add -A ||
    ! git -C "$repo" -c user.name=t -c user.email=t@example.invalid commit -qm fixture; then
    fail 'remote lint fixture'
  fi
  cat > "$tmp/fakebin/ssh" <<SH
#!/usr/bin/env bash
while [ "\$#" -gt 2 ]; do shift; done
printf '%s\n' "\$2" >> "$tmp/ssh.log"
# The remote host has its own environment, not this machine's governor.
unset FM_GOVERNOR_FIXTURE FM_GOVERNOR_DIR
export FM_USAGE_PROFILE=off
[ ! -e "$tmp/unreachable" ] || exit 255
if [ -e "$tmp/detach" ]; then
  HOME="$tmp/remote-home" exec python3 -c 'import subprocess, sys; sys.exit(subprocess.call(["bash", "-c", sys.argv[1]], start_new_session=True))' "\$2"
fi
if [ -e "$tmp/queue" ]; then
  case "\$2" in *FM_LINT_REMOTE=0*)
    printf 'firstmate governor: lint waiting (queued behind another test)\n' >&2
    if [ -e "$tmp/hang" ]; then exec sleep 3600; fi
    sleep 5
    printf 'fm-lint.sh: ShellCheck $REQUIRED (pinned $REQUIRED)\n' >&2
    printf 'confirmed receiving verdict\n'
    exit 1 ;;
  esac
fi
if [ -e "$tmp/hang" ]; then
  case "\$2" in *FM_LINT_REMOTE=0*) exec sleep 3600 ;; esac
fi
HOME="$tmp/remote-home" exec bash -c "\$2"
SH
  chmod +x "$tmp/fakebin/ssh"
  # The fixture host reports idle regardless of the actual shared host's load.
  cat > "$tmp/fakebin/python3" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = -c ]; then
  case "\${2:-}" in
    *os.getloadavg*)
      code=\$2
      shift 2
      exec "$(command -v python3)" -c 'import os, sys; path, code = sys.argv[1:3]; os.getloadavg = lambda: ((os.cpu_count() or 1) * 3 if os.path.exists(path) else 0, 0, 0); sys.argv = ["-c"] + sys.argv[3:]; exec(code)' "$tmp/overloaded" "\$code" "\$@"
      ;;
  esac
fi
exec "$(command -v python3)" "\$@"
SH
  chmod +x "$tmp/fakebin/python3"
  printf 'tester@fixture-host\n' > "$tmp/config/test-remote"
  out=$(cd "$repo" && PATH="$tmp/fakebin:$PATH" FM_CONFIG_OVERRIDE="$tmp/config" FM_TEST_REMOTE=1 \
    FM_LINT_SKIP_HOST_LOCK=1 bash bin/fm-lint.sh demo.sh 2>"$tmp/err") && rc=0 || rc=$?
  err=$(cat "$tmp/err")
  [ "$rc" = 1 ] || fail "remote findings did not fail the lint (rc=$rc): $out $err"
  assert_contains "$out" "SC2086" "the remote findings were not reported"
  assert_contains "$err" "linted on the remote test host" "the lint did not run on the remote test host"
  touch "$tmp/queue"
  out=$(cd "$repo" && PATH="$tmp/fakebin:$PATH" FM_CONFIG_OVERRIDE="$tmp/config" FM_TEST_REMOTE=1 \
    FM_LINT_REMOTE_SECONDS=3 FM_LINT_REMOTE_QUEUE_SECONDS=8 FM_TIMEOUT_GRACE=1 FM_LINT_SKIP_HOST_LOCK=1 \
    FM_DIAGNOSTICS=1 FM_DIAGNOSTICS_HOME="$tmp/timing" bash bin/fm-lint.sh demo.sh 2>"$tmp/queue.err") && rc=0 || rc=$?
  [ "$rc" = 1 ] || fail "a queued finding produced a false pass: $rc"
  assert_contains "$out" 'confirmed receiving verdict' "governor time consumed the remote execution deadline"
  assert_not_contains "$out" SC2086 "the sender repeated a completed remote lint"
  jq -es 'any(.[]; .operation=="remote-lint" and .previous=="remote-queue" and .step_ms>=4500)' \
    "$tmp/timing/firstmate/events.jsonl" >/dev/null || fail 'no separate remote lint queue time'
  touch "$tmp/hang"
  out=$(cd "$repo" && PATH="$tmp/fakebin:$PATH" FM_CONFIG_OVERRIDE="$tmp/config" FM_TEST_REMOTE=1 \
    FM_LINT_REMOTE_SECONDS=1 FM_LINT_REMOTE_QUEUE_SECONDS=1 FM_TIMEOUT_GRACE=1 FM_LINT_SKIP_HOST_LOCK=1 \
    bash bin/fm-lint.sh demo.sh 2>"$tmp/stalled.err") && rc=0 || rc=$?
  [ "$rc" = 1 ] || fail "a stalled queue lost its fallback: $rc"
  assert_contains "$out" SC2086 'a queue without admission exceeded its own allowance'
  rm -f "$tmp/queue" "$tmp/hang"
  grep -q "'bin/fm-lint.sh' 'demo.sh'" "$tmp/ssh.log" || fail "the remote side did not run the lint: $(cat "$tmp/ssh.log")"
  # The host keeps its shared object store (.history.git), never a run's copy.
  [ -z "$(ls "$tmp/remote-home/fm-test-remote" 2>/dev/null)" ] || fail 'the remote copy outlived the lint'
  # A lint sent to the remote host uses no local CPU, so this machine's
  # critical contention (bin/fm-governor.py) must not hold it.
  printf '{"hardware":{"cores":4,"memory":8589934592,"swap":0},"sample":{"outside":4,"runnable":40,"available":4294967296,"swapin":0,"psi_some":null,"psi_full":null,"pressure_level":1}}\n' > "$tmp/critical.json"
  out=$(cd "$repo" && PATH="$tmp/fakebin:$PATH" FM_CONFIG_OVERRIDE="$tmp/config" FM_TEST_REMOTE=1 \
    FM_LINT_SKIP_HOST_LOCK=1 FM_USAGE_PROFILE=occasional FM_GOVERNOR_DIR="$tmp/pool" \
    FM_GOVERNOR_FIXTURE="$tmp/critical.json" perl -e 'alarm shift; exec @ARGV' 60 \
    bash bin/fm-lint.sh demo.sh 2>"$tmp/err") && rc=0 || rc=$?
  err=$(cat "$tmp/err")
  [ "$rc" = 1 ] || fail "a remote lint waited for local contention (rc=$rc): $out $err"
  assert_contains "$err" "linted on the remote test host" "the governed lint did not go to the remote host"
  case "$err" in *"lint waiting"*) fail "a remote lint queued in this machine's governor: $err" ;; esac
  touch "$tmp/unreachable"
  out=$(cd "$repo" && PATH="$tmp/fakebin:$PATH" FM_CONFIG_OVERRIDE="$tmp/config" FM_TEST_REMOTE=1 \
    FM_LINT_SKIP_HOST_LOCK=1 bash bin/fm-lint.sh demo.sh 2>"$tmp/err") && rc=0 || rc=$?
  err=$(cat "$tmp/err")
  [ "$rc" = 1 ] || fail "the local lint after an unreachable host lost the findings (rc=$rc)"
  assert_contains "$err" "remote test host is unavailable; linting here" "an unreachable host was not reported"
  assert_contains "$out" "SC2086" "the local lint did not report the findings"
  # A connected transport which never returns a verdict must not hold lint.
  rm -f "$tmp/unreachable"
  touch "$tmp/hang"
  out=$(cd "$repo" && PATH="$tmp/fakebin:$PATH" FM_CONFIG_OVERRIDE="$tmp/config" FM_TEST_REMOTE=1 \
    FM_LINT_REMOTE_SECONDS=1 FM_TIMEOUT_GRACE=1 FM_LINT_SKIP_HOST_LOCK=1 bash bin/fm-lint.sh demo.sh 2>"$tmp/err") && rc=0 || rc=$?
  err=$(cat "$tmp/err")
  [ "$rc" = 1 ] || fail "timed remote fallback lost findings (rc=$rc): $out $err"
  assert_contains "$err" "remote lint ended without a verdict" "the deadline was not reported"
  assert_contains "$out" "SC2086" "the timed fallback did not lint here"
  rm -f "$tmp/hang"
  # A busy host still lints: its governor, not a fixed load threshold, admits
  # and paces the work, so a lint whose own load crosses a threshold is
  # neither refused nor killed.
  touch "$tmp/overloaded"
  out=$(cd "$repo" && PATH="$tmp/fakebin:$PATH" FM_CONFIG_OVERRIDE="$tmp/config" FM_TEST_REMOTE=1 \
    FM_LINT_SKIP_HOST_LOCK=1 bash bin/fm-lint.sh demo.sh 2>"$tmp/err") && rc=0 || rc=$?
  err=$(cat "$tmp/err")
  [ "$rc" = 1 ] || fail "a busy host lost the findings (rc=$rc): $out $err"
  assert_contains "$err" "linted on the remote test host" "a busy host refused the lint: $err"
  assert_contains "$out" "SC2086" "a busy host did not report the findings"
  rm -f "$tmp/overloaded"
  # Model a remote process outside the local timeout's process group.
  cat > "$tmp/fakebin/shellcheck" <<SH
#!/usr/bin/env bash
case "\${1:-}" in --version) exec "$(command -v shellcheck)" "\$@" ;; esac
case "\$PWD" in
  */fm-test-remote/*) printf '%s\n' "\$\$" > "$tmp/remote-pid"; exec sleep 3600 ;;
esac
exec "$(command -v shellcheck)" "\$@"
SH
  chmod +x "$tmp/fakebin/shellcheck"
  touch "$tmp/detach"
  out=$(cd "$repo" && PATH="$tmp/fakebin:$PATH" FM_CONFIG_OVERRIDE="$tmp/config" FM_TEST_REMOTE=1 \
    FM_LINT_REMOTE_SECONDS=15 FM_TIMEOUT_GRACE=1 FM_LINT_SKIP_HOST_LOCK=1 bash bin/fm-lint.sh demo.sh 2>"$tmp/err") && rc=0 || rc=$?
  [ "$rc" = 1 ] || fail "detached remote fallback lost findings (rc=$rc)"
  [ -s "$tmp/remote-pid" ] || fail 'the remote analyzer never started'
  local remote_pid attempt
  remote_pid=$(cat "$tmp/remote-pid")
  attempt=0
  while [ "$attempt" -lt 10 ]; do
    attempt=$((attempt + 1))
    kill -0 "$remote_pid" 2>/dev/null || break
    [ "$(ps -o stat= -p "$remote_pid" 2>/dev/null | cut -c 1)" != Z ] || break
    sleep 1
  done
  if kill -0 "$remote_pid" 2>/dev/null && [ "$(ps -o stat= -p "$remote_pid" 2>/dev/null | cut -c 1)" != Z ]; then
    kill -KILL "$remote_pid" 2>/dev/null || :
    fail "the remote analyzer survived its deadline (pid=$remote_pid)"
  fi
  rm -f "$tmp/remote-pid" "$tmp/detach" "$tmp/fakebin/shellcheck"
  # A lint whose roots all reuse a clean result runs no ShellCheck and stays here.
  cp "$ROOT/bin/fm-lint-cache.py" "$repo/bin/"
  # shellcheck disable=SC2016 # The script text is written literally.
  printf '#!/usr/bin/env bash\necho "${1:-}"\n' > "$repo/clean.sh"
  (cd "$repo" && FM_LINT_CACHE=1 FM_LINT_CACHE_DIR="$tmp/cache" FM_TEST_REMOTE=0 FM_LINT_SKIP_HOST_LOCK=1 \
    bash bin/fm-lint.sh clean.sh) >/dev/null 2>&1 || fail 'the clean fixture did not lint here'
  : > "$tmp/ssh.log"
  out=$(cd "$repo" && PATH="$tmp/fakebin:$PATH" FM_CONFIG_OVERRIDE="$tmp/config" FM_TEST_REMOTE=1 \
    FM_LINT_CACHE=1 FM_LINT_CACHE_DIR="$tmp/cache" bash bin/fm-lint.sh clean.sh 2>"$tmp/err") ||
    fail "a reused clean lint failed: $out $(cat "$tmp/err")"
  [ ! -s "$tmp/ssh.log" ] || fail "a fully reused lint went to the remote test host: $(cat "$tmp/ssh.log")"
  assert_contains "$(cat "$tmp/err")" "every root already passed clean" "a fully reused lint did not reuse here"
  pass "remote lint verdicts, deadlines, busy hosts, cleanup and local fallback"
}

test_fast_mode_catches_a_real_lint_defect() {
  if ! pinned_ready; then
    pass "SKIP (ShellCheck $REQUIRED not resolved): fast lint-defect regression check"
    return
  fi
  local tmp bad out rc
  tmp=$(fm_test_tmproot fm-lint-fast-bad)
  bad="$tmp/bad.sh"
  cat > "$bad" <<'SH'
#!/usr/bin/env bash
foo() {
  local a= b=
  echo "$a$b"
}
foo
SH
  rc=0
  out=$(GITHUB_ACTIONS='' CI='' "$LINT" --fast "$bad" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "fast lint mode passed a known-bad fixture"$'\n'"$out"
  assert_contains "$out" "SC1007" "fast lint mode did not report the expected ShellCheck finding"
  pass "fm-lint.sh --fast catches an ordinary shell lint defect"
}

test_changed_mode_lints_only_the_changed_file() {
  local tmp fakebin log diff_file out target
  tmp=$(fm_test_tmproot fm-lint-changed)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"
  log="$tmp/shellcheck.log"
  fm_lint_stub_shellcheck "$fakebin" "$log"
  diff_file="$tmp/diff.nul"
  target="bin/fm-install-shellcheck.sh"
  fm_lint_write_diff_file "$diff_file" "$target" "README.md"

  # Clear the ambient CI/GITHUB_ACTIONS signals so changed-file mode is actually
  # exercised: a CI run sets them and would otherwise force the full lint here.
  out=$(PATH="$fakebin:$PATH" GITHUB_ACTIONS='' CI='' FM_LINT_JOBS=1 \
    FM_TEST_GIT_BRANCH=feature \
    FM_TEST_GIT_DIFF_FILE="$diff_file" "$LINT" 2>&1) \
    || fail "changed-mode lint run failed"$'\n'"$out"
  [ "$(cat "$log")" = "$target" ] \
    || fail "changed-mode lint did not run ShellCheck on exactly the changed file"$'\n'"logged: $(cat "$log")"
  pass "fm-lint.sh changed mode lints only the changed canonical file"
}

test_ci_forces_full_lint_even_with_empty_diff() {
  local listed expected
  # No git stub: CI=true must short-circuit fm-lint.sh's mode selection before
  # it ever consults git, so this proves CI wins regardless of local diff state.
  listed=$(CI=true "$LINT" --list-files)
  expected=$(find bin bin/backends tests -maxdepth 1 -type f -name '*.sh' -print | LC_ALL=C sort)
  [ "$(printf '%s\n' "$listed" | LC_ALL=C sort)" = "$expected" ] \
    || fail "CI=true did not force the full canonical file set"
  pass "fm-lint.sh forces a full lint in CI even when the local diff would be empty"
}

test_main_branch_forces_full_lint() {
  local tmp fakebin listed expected
  tmp=$(fm_test_tmproot fm-lint-main-full)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"

  # Clear CI/GITHUB_ACTIONS so the on-main branch is what forces the full lint,
  # not the ambient CI signal a real CI run would otherwise supply.
  listed=$(PATH="$fakebin:$PATH" GITHUB_ACTIONS='' CI='' \
    FM_TEST_GIT_BRANCH=main "$LINT" --list-files)
  expected=$(find bin bin/backends tests -maxdepth 1 -type f -name '*.sh' -print | LC_ALL=C sort)
  [ "$(printf '%s\n' "$listed" | LC_ALL=C sort)" = "$expected" ] \
    || fail "fm-lint.sh did not force a full lint when HEAD is on main"
  pass "fm-lint.sh forces a full lint when HEAD is on main"
}

test_explicit_path_bypasses_changed_logic() {
  local tmp fakebin log out target
  tmp=$(fm_test_tmproot fm-lint-explicit-override)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"
  log="$tmp/shellcheck.log"
  fm_lint_stub_shellcheck "$fakebin" "$log"
  target="bin/fm-install-shellcheck.sh"

  # The git stub reports a broken merge-base, which would force a full lint
  # under the no-args default. Clearing CI/GITHUB_ACTIONS keeps changed-file
  # selection live so this proves the explicit path bypasses it, not that CI
  # already forced full mode. An explicit path must never even consult git.
  out=$(PATH="$fakebin:$PATH" GITHUB_ACTIONS='' CI='' FM_LINT_JOBS=1 \
    FM_TEST_GIT_MERGE_BASE_OK=0 \
    "$LINT" "$target" 2>&1) || fail "explicit-path lint failed"$'\n'"$out"
  [ "$(cat "$log")" = "$target" ] \
    || fail "explicit path lint did not run on exactly the requested file"$'\n'"logged: $(cat "$log")"
  pass "fm-lint.sh explicit paths bypass changed-file mode selection"
}

test_zero_changed_files_exits_clean() {
  local tmp fakebin diff_file out rc
  tmp=$(fm_test_tmproot fm-lint-zero-changed)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"
  diff_file="$tmp/diff.nul"
  : > "$diff_file"

  rc=0
  # Clear CI/GITHUB_ACTIONS so changed-file mode runs and can reach the empty
  # target set; a CI run would otherwise force a full lint instead.
  out=$(PATH="$fakebin:$PATH" GITHUB_ACTIONS='' CI='' FM_TEST_GIT_BRANCH=feature \
    FM_TEST_GIT_DIFF_FILE="$diff_file" "$LINT" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "zero changed lint targets must exit 0, got $rc"$'\n'"$out"
  assert_contains "$out" "ShellCheck 0.11.0" "zero-changed run did not print the ShellCheck version line"
  assert_contains "$out" "no changed lint targets" "zero-changed run did not note the empty target set"
  assert_contains "$out" "workflow files valid" \
    "zero-changed run skipped workflow YAML validation"
  pass "fm-lint.sh exits 0 with a note when the local branch has no changed lint targets"
}

test_list_files_respects_changed_mode() {
  local tmp fakebin diff_file listed
  tmp=$(fm_test_tmproot fm-lint-list-changed)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"
  diff_file="$tmp/diff.nul"
  # A real canonical file, a non-canonical file, and a canonical-looking path
  # that does not exist: only the first should survive into the listed set.
  fm_lint_write_diff_file "$diff_file" \
    "tests/fm-lint.test.sh" "docs/README.md" "bin/definitely-not-real-file.sh"

  # Clear CI/GITHUB_ACTIONS so --list-files reflects the changed set rather than
  # the full canonical set a CI run's ambient signals would otherwise force.
  listed=$(PATH="$fakebin:$PATH" GITHUB_ACTIONS='' CI='' FM_TEST_GIT_BRANCH=feature \
    FM_TEST_GIT_DIFF_FILE="$diff_file" "$LINT" --list-files)
  [ "$listed" = "tests/fm-lint.test.sh" ] \
    || fail "--list-files did not report the would-be changed set in changed mode"$'\n'"got: $listed"
  pass "fm-lint.sh --list-files reports the would-be changed set in changed mode"
}

fm_lint_assert_flag_log() {
  local flag_log=$1 expected_follow=$2 expected_exclude=$3
  [ -s "$flag_log" ] || fail "ShellCheck was not invoked; flag log is empty"
  awk -v follow="$expected_follow" -v exclude="$expected_exclude" '
    BEGIN { bad=0; saw=0 }
    /^external-sources=/ { saw=1; if ($0 != "external-sources=" follow) bad=1 }
    /^exclude=/ { if ($0 != "exclude=" exclude) bad=1 }
    END { exit (saw && !bad) ? 0 : 1 }
  ' "$flag_log" \
    || fail "ShellCheck flags were not external-sources=$expected_follow exclude=$expected_exclude"$'\n'"$(cat "$flag_log")"
}

test_changed_mode_drops_external_sources_and_excludes_cross_file_codes() {
  local tmp fakebin log flag_log mode_log diff_file telemetry out target
  tmp=$(fm_test_tmproot fm-lint-local-nox)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"
  log="$tmp/shellcheck.log"
  flag_log="$tmp/flags.log"
  mode_log="$tmp/mode.log"
  telemetry="$tmp/telemetry.tsv"
  fm_lint_stub_shellcheck "$fakebin" "$log"
  diff_file="$tmp/diff.nul"
  target="bin/fm-afk-launch.sh"
  fm_lint_write_diff_file "$diff_file" "$target"

  out=$(PATH="$fakebin:$PATH" GITHUB_ACTIONS='' CI='' FM_LINT_JOBS=1 \
    FM_TEST_GIT_BRANCH=feature \
    FM_TEST_GIT_DIFF_FILE="$diff_file" \
    FM_TEST_FLAG_LOG="$flag_log" FM_TEST_MODE_LOG="$mode_log" \
    "$LINT" --telemetry "$telemetry" 2>&1) \
    || fail "changed-mode local lint failed"$'\n'"$out"
  [ "$(cat "$log")" = "$target" ] \
    || fail "changed-mode lint did not run ShellCheck on exactly the changed file"$'\n'"logged: $(cat "$log")"
  [ "$(cat "$mode_log")" = on ] \
    || fail "changed-mode local lint disabled dataflow analysis"
  fm_lint_assert_flag_log "$flag_log" no "SC1091,SC2034,SC2153,SC2329"
  assert_contains "$out" "source following disabled" \
    "changed-mode local lint did not disclose dropped source following"
  assert_grep $'analysis_mode\tlocal' "$telemetry" \
    "telemetry did not record local analysis mode"
  assert_grep $'source_directives\t5' "$telemetry" \
    "telemetry did not count the changed root's source directives"
  assert_grep $'source_followed_directives\t0' "$telemetry" \
    "telemetry reported followed sources in no-external-sources mode"
  pass "fm-lint.sh changed mode drops source following and excludes cross-file codes"
}

test_changed_mode_invokes_shellcheck_once_per_root() {
  local tmp fakebin log flag_log diff_file out first second invocation_count
  tmp=$(fm_test_tmproot fm-lint-local-per-root)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"
  log="$tmp/shellcheck.log"
  flag_log="$tmp/flags.log"
  fm_lint_stub_shellcheck "$fakebin" "$log"
  diff_file="$tmp/diff.nul"
  first="bin/fm-install-shellcheck.sh"
  second="bin/fm-lint-workflows.sh"
  fm_lint_write_diff_file "$diff_file" "$first" "$second"

  out=$(PATH="$fakebin:$PATH" GITHUB_ACTIONS='' CI='' FM_LINT_JOBS=1 \
    FM_TEST_GIT_BRANCH=feature FM_TEST_GIT_DIFF_FILE="$diff_file" \
    FM_TEST_FLAG_LOG="$flag_log" "$LINT" 2>&1) \
    || fail "changed-mode per-root lint failed"$'\n'"$out"
  [ "$(LC_ALL=C sort "$log")" = "$first"$'\n'"$second" ] \
    || fail "changed-mode lint did not analyze both changed roots"$'\n'"logged: $(cat "$log")"
  invocation_count=$(grep -c '^external-sources=' "$flag_log" || true)
  [ "$invocation_count" -eq 2 ] \
    || fail "changed-mode lint used $invocation_count ShellCheck calls for two roots"
  fm_lint_assert_flag_log "$flag_log" no "SC1091,SC2034,SC2153,SC2329"
  pass "fm-lint.sh changed mode invokes ShellCheck once per root"
}

test_ci_keeps_external_sources_without_local_exclusions() {
  local tmp fakebin log flag_log mode_log fixture out
  tmp=$(fm_test_tmproot fm-lint-ci-follow)
  fakebin=$(fm_fakebin "$tmp")
  fixture="$tmp/fixture.sh"
  log="$tmp/shellcheck.log"
  flag_log="$tmp/flags.log"
  mode_log="$tmp/mode.log"
  cat > "$fixture" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${1:-ok}"
SH
  fm_lint_stub_shellcheck "$fakebin" "$log"

  out=$(PATH="$fakebin:$PATH" CI=true GITHUB_ACTIONS=true FM_LINT_JOBS=1 \
    FM_TEST_FLAG_LOG="$flag_log" FM_TEST_MODE_LOG="$mode_log" \
    "$LINT" "$fixture" 2>&1) \
    || fail "CI lint with explicit path failed"$'\n'"$out"
  [ "$(cat "$mode_log")" = on ] \
    || fail "CI lint disabled dataflow analysis"
  fm_lint_assert_flag_log "$flag_log" yes none
  pass "fm-lint.sh CI keeps source following without the local exclusion list"
}

test_main_branch_keeps_external_sources() {
  local tmp fakebin log flag_log out
  tmp=$(fm_test_tmproot fm-lint-main-follow)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"
  log="$tmp/shellcheck.log"
  flag_log="$tmp/flags.log"
  fm_lint_stub_shellcheck "$fakebin" "$log"

  out=$(PATH="$fakebin:$PATH" GITHUB_ACTIONS='' CI='' FM_LINT_JOBS=1 \
    FM_TEST_GIT_BRANCH=main \
    FM_TEST_FLAG_LOG="$flag_log" "$LINT" 2>&1) \
    || fail "main-branch lint failed"$'\n'"$out"
  fm_lint_assert_flag_log "$flag_log" yes none
  pass "fm-lint.sh on main keeps source following without the local exclusion list"
}

test_merge_base_less_keeps_external_sources() {
  local tmp fakebin log flag_log out
  tmp=$(fm_test_tmproot fm-lint-nomergebase-follow)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"
  log="$tmp/shellcheck.log"
  flag_log="$tmp/flags.log"
  fm_lint_stub_shellcheck "$fakebin" "$log"

  out=$(PATH="$fakebin:$PATH" GITHUB_ACTIONS='' CI='' FM_LINT_JOBS=1 \
    FM_TEST_GIT_BRANCH=feature FM_TEST_GIT_MERGE_BASE_OK=0 \
    FM_TEST_FLAG_LOG="$flag_log" "$LINT" 2>&1) \
    || fail "merge-base-less lint failed"$'\n'"$out"
  fm_lint_assert_flag_log "$flag_log" yes none
  pass "fm-lint.sh without a merge-base keeps source following without the local exclusion list"
}

test_explicit_path_keeps_external_sources() {
  local tmp fakebin log flag_log out target
  tmp=$(fm_test_tmproot fm-lint-explicit-follow)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"
  log="$tmp/shellcheck.log"
  flag_log="$tmp/flags.log"
  fm_lint_stub_shellcheck "$fakebin" "$log"
  target="bin/fm-install-shellcheck.sh"

  out=$(PATH="$fakebin:$PATH" GITHUB_ACTIONS='' CI='' FM_LINT_JOBS=1 \
    FM_TEST_GIT_BRANCH=feature \
    FM_TEST_FLAG_LOG="$flag_log" "$LINT" "$target" 2>&1) \
    || fail "explicit-path lint failed"$'\n'"$out"
  fm_lint_assert_flag_log "$flag_log" yes none
  pass "fm-lint.sh explicit paths keep source following"
}

test_fast_mode_on_a_local_branch_keeps_source_following() {
  local tmp fakebin log flag_log mode_log diff_file out target
  tmp=$(fm_test_tmproot fm-lint-fast-follow)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"
  log="$tmp/shellcheck.log"
  flag_log="$tmp/flags.log"
  mode_log="$tmp/mode.log"
  fm_lint_stub_shellcheck "$fakebin" "$log"
  diff_file="$tmp/diff.nul"
  target="bin/fm-install-shellcheck.sh"
  fm_lint_write_diff_file "$diff_file" "$target"

  out=$(PATH="$fakebin:$PATH" GITHUB_ACTIONS='' CI='' FM_LINT_JOBS=1 \
    FM_TEST_GIT_BRANCH=feature \
    FM_TEST_GIT_DIFF_FILE="$diff_file" \
    FM_TEST_FLAG_LOG="$flag_log" FM_TEST_MODE_LOG="$mode_log" \
    "$LINT" --fast 2>&1) \
    || fail "fast local-branch lint failed"$'\n'"$out"
  [ "$(cat "$mode_log")" = off ] \
    || fail "fast local-branch lint did not disable extended analysis"
  fm_lint_assert_flag_log "$flag_log" yes none
  pass "fm-lint.sh --fast on a local branch keeps source following"
}

test_changed_mode_hides_cross_file_codes_that_ci_still_sees() {
  if ! pinned_ready; then
    pass "SKIP (ShellCheck $REQUIRED not resolved): changed-mode exclusion behavior"
    return
  fi
  local tmp fakebin diff_file fixture out rc test_root lint
  tmp=$(fm_test_tmproot fm-lint-local-exclude-behavior)
  test_root="$tmp/repo"
  mkdir -p "$test_root/bin/backends" "$test_root/tests" "$test_root/.github/workflows"
  lint="$test_root/bin/fm-lint.sh"
  cp "$LINT" "$lint"
  cp "$ROOT/bin/fm-lint-workflows.sh" "$test_root/bin/"
  cp "$ROOT"/.github/workflows/* "$test_root/.github/workflows/"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$test_root/bin/backends/noop.sh"
  fixture="$test_root/tests/fm-lint-local-exclude-fixture.test.sh"
  cat > "$fixture" <<'SH'
#!/usr/bin/env bash
# Assigned here and only consumed by a library the local gate does not follow.
cross_file_only=1
outer() {
  (
    # Defined here and only invoked by a library the local gate does not follow.
    cross_file_helper() {
      printf 'ok\n'
    }
    printf 'hi\n'
  )
}
outer
SH
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"
  diff_file="$tmp/diff.nul"
  fm_lint_write_diff_file "$diff_file" "tests/fm-lint-local-exclude-fixture.test.sh"

  rc=0
  out=$(PATH="$fakebin:$PATH" GITHUB_ACTIONS='' CI='' FM_LINT_JOBS=1 \
    FM_TEST_GIT_BRANCH=feature \
    FM_TEST_GIT_DIFF_FILE="$diff_file" "$lint" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] \
    || fail "changed-mode local lint failed a cross-file-only fixture"$'\n'"$out"
  assert_not_contains "$out" "SC2034" "changed-mode local lint still reported SC2034"
  assert_not_contains "$out" "SC2329" "changed-mode local lint still reported SC2329"

  rc=0
  out=$("$lint" "$fixture" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "explicit-path lint passed a cross-file-only fixture"$'\n'"$out"
  assert_contains "$out" "SC2034" "explicit-path lint did not keep SC2034"
  assert_contains "$out" "SC2329" "explicit-path lint did not keep SC2329"
  rm -f "$fixture"
  pass "fm-lint.sh changed mode excludes cross-file codes that explicit paths still report"
}

test_pins_an_explicit_version() {
  [ -n "$REQUIRED" ] || fail "fm-lint.sh --required-version printed nothing"
  # The captain-agreed pin: adopt ShellCheck 0.11.0's rule set consistently,
  # which is also what drops the upstream-retired, false-positive-prone SC2015.
  assert_contains "$REQUIRED" "0.11.0" "fm-lint.sh must pin ShellCheck 0.11.0"
  pass "fm-lint.sh pins an explicit ShellCheck version ($REQUIRED)"
}

test_installer_retries_transient_download_failure() {
  local tmp fakebin destination out
  tmp=$(fm_test_tmproot fm-shellcheck-download)
  fakebin=$(fm_fakebin "$tmp")
  destination="$tmp/bin"

  fm_install_stub_uname "$fakebin"
  fm_install_stub_curl "$fakebin"
  fm_install_stub_hasher "$fakebin" sha256sum
  fm_install_stub_tar_shellcheck "$fakebin"
  fm_install_stub_sleep "$fakebin"

  # Reproduce the CI incident: the release endpoint returned 503 for all three
  # formerly configured attempts before recovering. Force linux/x86_64 so the
  # retry path stays the CI archive even when this suite runs on macOS.
  out=$(CURL_COUNT="$tmp/curl-count" CURL_FAIL_UNTIL=3 \
    SHA256_STUB_HASH="$SHELLCHECK_SHA_LINUX_X86_64" \
    FM_TEST_UNAME_S=Linux FM_TEST_UNAME_M=x86_64 \
    PATH="$fakebin:$PATH" "$INSTALLER" "$destination" 2>&1) \
    || fail "installer did not recover from a transient download failure"$'\n'"$out"
  [ "$(cat "$tmp/curl-count")" -eq 4 ] || fail "installer did not recover after three failed downloads"
  assert_contains "$out" "download attempt 3 failed; retrying" "installer did not disclose its third retry"
  [ -x "$destination/shellcheck" ] || fail "installer did not install ShellCheck after retrying"
  pass "ShellCheck installer retries a transient download failure"
}

test_installer_selects_platform_archive_url_and_checksum() {
  local tmp fakebin destination out url_log uname_s uname_m archive sha
  tmp=$(fm_test_tmproot fm-shellcheck-platform)
  fakebin=$(fm_fakebin "$tmp")
  destination="$tmp/bin"
  url_log="$tmp/curl-url.log"

  fm_install_stub_uname "$fakebin"
  fm_install_stub_curl "$fakebin"
  fm_install_stub_hasher "$fakebin" sha256sum
  fm_install_stub_tar_shellcheck "$fakebin"
  fm_install_stub_sleep "$fakebin"

  while IFS=$'\t' read -r uname_s uname_m archive sha; do
    [ -n "$uname_s" ] || continue
    rm -rf "$destination"
    : > "$url_log"
    out=$(CURL_URL_LOG="$url_log" SHA256_STUB_HASH="$sha" \
      FM_TEST_UNAME_S="$uname_s" FM_TEST_UNAME_M="$uname_m" \
      PATH="$fakebin:$PATH" "$INSTALLER" "$destination" 2>&1) \
      || fail "installer failed for ${uname_s}/${uname_m}"$'\n'"$out"
    assert_contains "$(cat "$url_log")" "$archive" \
      "installer did not download $archive for ${uname_s}/${uname_m}"
    assert_contains "$(cat "$url_log")" \
      "https://github.com/koalaman/shellcheck/releases/download/v${REQUIRED}/${archive}" \
      "installer used the wrong URL for ${uname_s}/${uname_m}"
    [ -x "$destination/shellcheck" ] || fail "installer did not install ShellCheck for ${uname_s}/${uname_m}"
  done <<EOF
Linux	x86_64	shellcheck-v${REQUIRED}.linux.x86_64.tar.xz	$SHELLCHECK_SHA_LINUX_X86_64
Linux	amd64	shellcheck-v${REQUIRED}.linux.x86_64.tar.xz	$SHELLCHECK_SHA_LINUX_X86_64
Linux	aarch64	shellcheck-v${REQUIRED}.linux.aarch64.tar.xz	$SHELLCHECK_SHA_LINUX_AARCH64
Linux	arm64	shellcheck-v${REQUIRED}.linux.aarch64.tar.xz	$SHELLCHECK_SHA_LINUX_AARCH64
Darwin	x86_64	shellcheck-v${REQUIRED}.darwin.x86_64.tar.xz	$SHELLCHECK_SHA_DARWIN_X86_64
Darwin	amd64	shellcheck-v${REQUIRED}.darwin.x86_64.tar.xz	$SHELLCHECK_SHA_DARWIN_X86_64
Darwin	arm64	shellcheck-v${REQUIRED}.darwin.aarch64.tar.xz	$SHELLCHECK_SHA_DARWIN_AARCH64
Darwin	aarch64	shellcheck-v${REQUIRED}.darwin.aarch64.tar.xz	$SHELLCHECK_SHA_DARWIN_AARCH64
EOF
  pass "ShellCheck installer selects the official archive, URL, and checksum per OS/arch"
}

test_installer_rejects_wrong_checksum() {
  local tmp fakebin destination out rc
  tmp=$(fm_test_tmproot fm-shellcheck-badsum)
  fakebin=$(fm_fakebin "$tmp")
  destination="$tmp/bin"

  fm_install_stub_uname "$fakebin"
  fm_install_stub_curl "$fakebin"
  fm_install_stub_hasher "$fakebin" sha256sum
  fm_install_stub_tar_shellcheck "$fakebin"
  fm_install_stub_sleep "$fakebin"

  rc=0
  out=$(SHA256_STUB_HASH=0000000000000000000000000000000000000000000000000000000000000000 \
    FM_TEST_UNAME_S=Linux FM_TEST_UNAME_M=x86_64 \
    PATH="$fakebin:$PATH" "$INSTALLER" "$destination" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "installer accepted a wrong checksum"$'\n'"$out"
  assert_contains "$out" "checksum mismatch" "installer did not report a checksum mismatch"
  assert_contains "$out" "shellcheck-v${REQUIRED}.linux.x86_64.tar.xz" \
    "mismatch did not name the selected archive"
  assert_contains "$out" "$SHELLCHECK_SHA_LINUX_X86_64" \
    "mismatch did not name the pinned linux/x86_64 checksum"
  [ ! -e "$destination/shellcheck" ] || fail "installer installed ShellCheck after a checksum mismatch"
  pass "ShellCheck installer rejects a wrong checksum"
}

test_installer_falls_back_to_shasum() {
  local tmp fakebin destination out hasher_log tool
  tmp=$(fm_test_tmproot fm-shellcheck-shasum)
  fakebin=$(fm_fakebin "$tmp")
  destination="$tmp/bin"
  hasher_log="$tmp/hasher.log"

  for tool in bash dirname mktemp rm awk mkdir install cat chmod; do
    ln -s "$(command -v "$tool")" "$fakebin/$tool"
  done
  fm_install_stub_uname "$fakebin"
  fm_install_stub_curl "$fakebin"
  fm_install_stub_hasher "$fakebin" shasum
  fm_install_stub_tar_shellcheck "$fakebin"
  fm_install_stub_sleep "$fakebin"

  # Restricted PATH: shasum is present, sha256sum is not.
  : > "$hasher_log"
  out=$(CURL_URL_LOG="$tmp/curl-url.log" HASHER_LOG="$hasher_log" \
    SHA256_STUB_HASH="$SHELLCHECK_SHA_LINUX_X86_64" \
    FM_TEST_UNAME_S=Linux FM_TEST_UNAME_M=x86_64 \
    PATH="$fakebin" "$INSTALLER" "$destination" 2>&1) \
    || fail "installer did not fall back to shasum -a 256"$'\n'"$out"
  assert_grep 'shasum -a 256' "$hasher_log" "installer did not invoke shasum -a 256"
  [ -x "$destination/shellcheck" ] || fail "installer did not install ShellCheck via shasum"
  pass "ShellCheck installer falls back to shasum -a 256 when sha256sum is absent"
}

test_installer_prefers_sha256sum_over_shasum() {
  local tmp fakebin destination hasher_log
  tmp=$(fm_test_tmproot fm-shellcheck-sha256sum-pref)
  fakebin=$(fm_fakebin "$tmp")
  destination="$tmp/bin"
  hasher_log="$tmp/hasher.log"

  fm_install_stub_uname "$fakebin"
  fm_install_stub_curl "$fakebin"
  fm_install_stub_hasher "$fakebin" sha256sum
  fm_install_stub_hasher "$fakebin" shasum
  fm_install_stub_tar_shellcheck "$fakebin"
  fm_install_stub_sleep "$fakebin"

  : > "$hasher_log"
  PATH="$fakebin:$PATH" HASHER_LOG="$hasher_log" \
    SHA256_STUB_HASH="$SHELLCHECK_SHA_LINUX_X86_64" \
    FM_TEST_UNAME_S=Linux FM_TEST_UNAME_M=x86_64 \
    "$INSTALLER" "$destination" >/dev/null \
    || fail "installer failed when both hashers were present"
  assert_grep 'sha256sum' "$hasher_log" "installer did not prefer sha256sum"
  if grep -q 'shasum' "$hasher_log"; then
    fail "installer invoked shasum even though sha256sum was present"$'\n'"$(cat "$hasher_log")"
  fi
  pass "ShellCheck installer prefers sha256sum when both hashers are present"
}

test_installer_rejects_unsupported_platform() {
  local tmp fakebin destination out rc
  tmp=$(fm_test_tmproot fm-shellcheck-unsupported)
  fakebin=$(fm_fakebin "$tmp")
  destination="$tmp/bin"

  fm_install_stub_uname "$fakebin"
  fm_install_stub_curl "$fakebin"

  rc=0
  out=$(FM_TEST_UNAME_S=FreeBSD FM_TEST_UNAME_M=amd64 \
    PATH="$fakebin:$PATH" "$INSTALLER" "$destination" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "installer accepted an unsupported OS"$'\n'"$out"
  assert_contains "$out" "unsupported platform" "installer did not name the unsupported platform"
  assert_contains "$out" "FreeBSD-amd64" "installer did not report the detected OS/arch"

  rc=0
  out=$(FM_TEST_UNAME_S=Linux FM_TEST_UNAME_M=ppc64le \
    PATH="$fakebin:$PATH" "$INSTALLER" "$destination" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "installer accepted an unsupported architecture"$'\n'"$out"
  assert_contains "$out" "unsupported platform" "installer did not reject linux/ppc64le"
  pass "ShellCheck installer rejects an unsupported OS or architecture"
}

test_missing_shellcheck_fails_closed() {
  local tmp fakebin out rc tool
  tmp=$(fm_test_tmproot fm-lint-noshellcheck)
  fakebin=$(fm_fakebin "$tmp")
  for tool in bash dirname; do
    ln -s "$(command -v "$tool")" "$fakebin/$tool"
  done
  rc=0
  out=$(PATH="$fakebin" CI=true GITHUB_ACTIONS=true "$LINT" 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "missing ShellCheck expected exit 1, got $rc"$'\n'"$out"
  assert_contains "$out" "ShellCheck not found" \
    "missing ShellCheck did not name the required linter"
  assert_contains "$out" "$REQUIRED" \
    "missing ShellCheck did not name the pinned version"
  assert_contains "$out" "fm-install-shellcheck.sh" \
    "missing ShellCheck did not name the pinned installer"
  pass "missing ShellCheck fails closed"
}

test_rejects_wrong_shellcheck_version() {
  # Version-independent: a fake shellcheck reporting a different version must be
  # refused before any lint, proving local and CI cannot silently diverge.
  local tmp fakebin out rc
  tmp=$(fm_test_tmproot fm-lint-ver)
  fakebin=$(fm_fakebin "$tmp")
  cat > "$fakebin/shellcheck" <<'SH'
#!/usr/bin/env bash
if [ "$1" = "--version" ]; then
  printf 'ShellCheck - shell script analysis tool\nversion: 0.9.9\nlicense: x\nwebsite: y\n'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/shellcheck"
  rc=0
  out=$(PATH="$fakebin:$PATH" "$LINT" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "fm-lint.sh accepted a shellcheck version other than the pin"$'\n'"$out"
  assert_contains "$out" "$REQUIRED" "fm-lint.sh did not name the required version on mismatch"
  assert_contains "$out" "0.9.9" "fm-lint.sh did not report the resolved (wrong) version"
  pass "fm-lint.sh refuses to lint under a non-pinned ShellCheck version"
}

test_catches_a_real_lint_defect() {
  if ! pinned_ready; then
    pass "SKIP (ShellCheck $REQUIRED not resolved): lint-defect regression check"
    return
  fi
  # A script with a genuine ShellCheck finding must make the one owner exit
  # non-zero, proving local now runs real shellcheck instead of the old no-op
  # lint step. We deliberately do NOT assert SC2015 (PR 475's actual failure):
  # ShellCheck removed SC2015 in the pinned 0.11.0, so asserting it would make
  # this test itself version-fragile - the very trap being fixed. SC1007 is a
  # warning present at default severity (and is itself one of the recurring
  # classes that slipped through, PR 474).
  local tmp bad out rc
  tmp=$(fm_test_tmproot fm-lint-bad)
  mkdir -p "$tmp"
  bad="$tmp/bad.sh"
  cat > "$bad" <<'SH'
#!/usr/bin/env bash
foo() {
  local a= b=
  echo "$a$b"
}
foo
SH
  rc=0
  out=$("$LINT" "$bad" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "fm-lint.sh passed a known-bad fixture"$'\n'"$out"
  assert_contains "$out" "SC1007" "fm-lint.sh did not report the expected ShellCheck finding"
  pass "fm-lint.sh catches a real lint defect the old no-op gate passed"
}

test_rejects_direct_beads_cli_invocations() {
  local tmp fakebin log lint_copy invocation out rc
  tmp=$(fm_test_tmproot fm-lint-backend-purity)
  fakebin=$(fm_fakebin "$tmp")
  log="$tmp/shellcheck.log"
  mkdir -p "$tmp/repo/bin/backends" "$tmp/repo/tests"
  lint_copy="$tmp/repo/bin/fm-lint.sh"
  cp "$LINT" "$lint_copy"
  cat > "$tmp/repo/bin/fm-lint-workflows.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$tmp/repo/bin/backends/noop.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$tmp/repo/tests/noop.test.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$lint_copy" "$tmp/repo/bin/fm-lint-workflows.sh"
  fm_lint_stub_shellcheck "$fakebin" "$log"

  for invocation in \
    'bd update fm-example --status in_progress' \
    'BD_ACTOR=firstmate bd update fm-example --status closed' \
    'env bd close fm-example' \
    'env -i BD_ACTOR=firstmate bd close fm-example' \
    'env -u BD_ACTOR bd close fm-example' \
    'env -- bd close fm-example' \
    '/usr/local/bin/bd close fm-example' \
    '"/usr/local/bin/bd" close fm-example' \
    "'/usr/local/bin/bd' close fm-example" \
    "b'd' close fm-example" \
    "/usr/local/bin/b'd' close fm-example" \
    "\$'bd' close fm-example" \
    '$"bd" close fm-example' \
    "\$'\\x62\\x64' close fm-example" \
    "\$'\\142\\144' close fm-example" \
    "b\$'\\x64' close fm-example"
  do
    printf '#!/usr/bin/env bash\n%s\n' "$invocation" > "$tmp/repo/bin/direct-beads.sh"
    rc=0
    out=$(cd "$tmp/repo" && CI=true PATH="$fakebin:$PATH" "$lint_copy" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "lint accepted a direct Beads CLI invocation: $invocation"
    assert_contains "$out" "direct Beads CLI invocation bypasses tasks-axi" \
      "lint did not identify the backend-boundary violation: $invocation"
  done
  pass "fm-lint.sh rejects direct Beads CLI invocations in firstmate core"
}

test_rejects_direct_beads_cli_in_explicit_core_path() {
  local tmp fakebin log lint_copy target spelling out rc
  tmp=$(fm_test_tmproot fm-lint-explicit-backend-purity)
  fakebin=$(fm_fakebin "$tmp")
  log="$tmp/shellcheck.log"
  mkdir -p "$tmp/repo/bin/backends"
  lint_copy="$tmp/repo/bin/fm-lint.sh"
  target="$tmp/repo/bin/direct-beads.sh"
  cp "$LINT" "$lint_copy"
  printf '#!/usr/bin/env bash\nbd close fm-example\n' > "$target"
  chmod +x "$lint_copy"
  fm_lint_stub_shellcheck "$fakebin" "$log"

  for spelling in bin/direct-beads.sh bin/../bin/direct-beads.sh; do
    rc=0
    out=$(cd "$tmp/repo" && PATH="$fakebin:$PATH" "$lint_copy" "$spelling" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "explicit core path bypassed backend-purity lint: $spelling"
    assert_contains "$out" "direct Beads CLI invocation bypasses tasks-axi" \
      "explicit core path did not report the backend-boundary violation: $spelling"
  done
  pass "fm-lint.sh enforces backend purity for explicit core paths"
}

test_ignores_ambient_shellcheck_opts() {
  if ! pinned_ready; then
    pass "SKIP (ShellCheck $REQUIRED not resolved): ambient options regression check"
    return
  fi
  local tmp bad out rc
  tmp=$(fm_test_tmproot fm-lint-opts)
  mkdir -p "$tmp"
  bad="$tmp/bad.sh"
  cat > "$bad" <<'SH'
#!/usr/bin/env bash
foo() {
  local a= b=
  echo "$a$b"
}
foo
SH
  rc=0
  out=$(SHELLCHECK_OPTS='--exclude=SC1007' "$LINT" "$bad" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "fm-lint.sh allowed ambient SHELLCHECK_OPTS to hide a finding"$'\n'"$out"
  assert_contains "$out" "SC1007" "fm-lint.sh did not neutralize ambient SHELLCHECK_OPTS"
  pass "fm-lint.sh ignores ambient ShellCheck options"
}

test_clean_fixture_passes() {
  if ! pinned_ready; then
    pass "SKIP (ShellCheck $REQUIRED not resolved): clean fixture check"
    return
  fi
  local tmp good rc
  tmp=$(fm_test_tmproot fm-lint-good)
  mkdir -p "$tmp"
  good="$tmp/good.sh"
  cat > "$good" <<'SH'
#!/usr/bin/env bash
set -eu
if [ -n "${1:-}" ] && [ -d "$1" ]; then
  printf 'ok\n'
fi
SH
  rc=0
  "$LINT" "$good" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || fail "fm-lint.sh flagged a clean fixture (exit $rc)"
  pass "fm-lint.sh passes a clean fixture"
}

test_jobs_are_deterministic_and_complete() {
  if ! pinned_ready; then
    pass "SKIP (ShellCheck $REQUIRED not resolved): deterministic bounded jobs check"
    return
  fi
  local tmp good bad_a bad_b out_clean_1 out_clean_2 out_fail_1 out_fail_2 out_fail_2b
  local telemetry telemetry_out cleanup_tmp cleanup_out rc_clean_1 rc_clean_2 rc_fail_1 rc_fail_2 rc_fail_2b rc_bad_jobs
  tmp=$(fm_test_tmproot fm-lint-jobs)
  mkdir -p "$tmp"
  good="$tmp/good.sh"
  bad_a="$tmp/bad-a.sh"
  bad_b="$tmp/bad-b.sh"
  telemetry="$tmp/telemetry.tsv"
  cat > "$good" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${1:-ok}"
SH
  cat > "$bad_a" <<'SH'
#!/usr/bin/env bash
bad_a() {
  local a= b=
  printf '%s\n' "$a$b"
}
SH
  cat > "$bad_b" <<'SH'
#!/usr/bin/env bash
bad_b() {
  printf '%s\n' $1
}
SH

  rc_clean_1=0
  out_clean_1=$(FM_LINT_JOBS=1 "$LINT" "$good" 2>&1) || rc_clean_1=$?
  rc_clean_2=0
  out_clean_2=$(FM_LINT_JOBS=2 "$LINT" "$good" 2>&1) || rc_clean_2=$?
  [ "$rc_clean_1" -eq 0 ] && [ "$rc_clean_2" -eq 0 ] || fail "clean jobs=1/jobs=2 paths must both pass"
  [ "$out_clean_1" = "$out_clean_2" ] || fail "clean jobs=1/jobs=2 output differs"

  rc_fail_1=0
  out_fail_1=$(FM_LINT_JOBS=1 "$LINT" "$bad_a" "$bad_b" 2>&1) || rc_fail_1=$?
  rc_fail_2=0
  out_fail_2=$(FM_LINT_JOBS=2 "$LINT" "$bad_a" "$bad_b" 2>&1) || rc_fail_2=$?
  rc_fail_2b=0
  out_fail_2b=$(FM_LINT_JOBS=2 "$LINT" "$bad_a" "$bad_b" 2>&1) || rc_fail_2b=$?
  [ "$rc_fail_1" -ne 0 ] && [ "$rc_fail_1" -eq "$rc_fail_2" ] && [ "$rc_fail_2" -eq "$rc_fail_2b" ] \
    || fail "failing jobs=1/jobs=2 exit results differ: $rc_fail_1/$rc_fail_2/$rc_fail_2b"
  [ "$out_fail_1" = "$out_fail_2" ] && [ "$out_fail_2" = "$out_fail_2b" ] \
    || fail "failing diagnostics are not byte-identical and deterministic across jobs"
  assert_contains "$out_fail_1" "SC1007" "the first failing root diagnostic was lost"
  assert_contains "$out_fail_1" "SC2086" "the later failing root diagnostic was lost"
  rc_bad_jobs=0
  FM_LINT_JOBS=3 "$LINT" "$good" >/dev/null 2>&1 || rc_bad_jobs=$?
  [ "$rc_bad_jobs" -eq 2 ] || fail "the lint owner must reject unbounded worker counts"

  telemetry_out=$(FM_LINT_JOBS=2 FM_LINT_TELEMETRY="$telemetry" "$LINT" "$good" 2>&1) \
    || fail "telemetry-enabled clean lint failed"
  [ "$telemetry_out" = "$out_clean_2" ] || fail "quiet telemetry changed routine lint output"
  assert_grep $'format\tfm-lint-telemetry-v1' "$telemetry" "telemetry format marker is missing"
  assert_grep $'analysis_mode\tfull' "$telemetry" "telemetry did not record full analysis mode"
  assert_grep $'jobs\t1' "$telemetry" "host lock did not cap concurrent jobs"
  assert_grep $'root_count\t1' "$telemetry" "telemetry did not record root count"
  assert_grep $'wall_seconds\t' "$telemetry" "telemetry did not record wall time"
  assert_grep $'user_seconds\t' "$telemetry" "telemetry did not record user CPU"
  assert_grep $'system_seconds\t' "$telemetry" "telemetry did not record system CPU"
  assert_grep $'max_worker_rss_kib\t' "$telemetry" "telemetry did not record maximum RSS"
  assert_grep $'source_boundary_directives\t' "$telemetry" "telemetry did not record source-graph boundaries"
  assert_grep $'shellcheck_processes_start\t' "$telemetry" "telemetry did not record competing ShellCheck conditions"

  cleanup_tmp="$tmp/lint-tmp"
  mkdir -p "$cleanup_tmp"
  cleanup_out=$(TMPDIR="$cleanup_tmp" FM_LINT_JOBS=2 "$LINT" "$good" 2>&1) \
    || fail "cleanup fixture lint failed"
  [ "$cleanup_out" = "$out_clean_2" ] || fail "cleanup fixture changed routine diagnostics"
  [ -z "$(find "$cleanup_tmp" -mindepth 1 -maxdepth 1 -name 'fm-lint.*' -print -quit)" ] \
    || fail "bounded lint left temporary worker state behind"
  pass "jobs=1 and jobs=2 preserve deterministic diagnostics, failures, cleanup bounds, and quiet telemetry"
}

# Exercise the real address-space limit without committing resident memory.
test_local_full_sources_address_space() {
  local tmp fakebin out
  if ! ( ulimit -v 3145728 ) 2>/dev/null; then
    pass "SKIP (host cannot enforce the address-space cap): full source reservation"
    return
  fi
  tmp=$(fm_test_tmproot fm-lint-address-space)
  fakebin=$(fm_fakebin "$tmp")
  cat > "$fakebin/getconf" <<'SHMEM'
#!/usr/bin/env bash
case "$1" in _PHYS_PAGES) printf '1048576\n' ;; PAGE_SIZE) printf '4096\n' ;; esac
SHMEM
  cat > "$fakebin/shellcheck" <<'PYMEM'
#!/usr/bin/env python3
import mmap
import sys
if "--version" in sys.argv:
    print("version: 0.11.0")
else:
    try:
        reservation = mmap.mmap(-1, 2 * 1024**3, flags=mmap.MAP_PRIVATE, prot=0)
    except (OSError, MemoryError):
        sys.exit(251)
    assert "--external-sources" in sys.argv
    assert "--extended-analysis=false" not in sys.argv
    print("full-sources-reservation-ok")
PYMEM
  chmod +x "$fakebin/getconf" "$fakebin/shellcheck"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/good.sh"
  out=$(PATH="$fakebin:$PATH" FM_LINT_REQUIRE_BOUNDS=0 "$LINT" "$tmp/good.sh" 2>&1) \
    || fail "local full source analysis exhausted its virtual address space"$'\n'"$out"
  assert_contains "$out" "full-sources-reservation-ok" "full source analysis did not complete"
  pass "local source analysis has room for virtual reservations"
}

test_local_memory_cap() {
  local tmp fakebin out rc=0
  tmp=$(fm_test_tmproot fm-lint-local-memory)
  fakebin=$(fm_fakebin "$tmp")
  cat > "$fakebin/shellcheck" <<'PYMEM'
#!/usr/bin/env python3
import resource
import sys
if "--version" in sys.argv:
    print("version: 0.11.0")
else:
    cap = resource.getrlimit(resource.RLIMIT_AS)[0]
    assert 0 < cap <= 12582912 * 1024, cap
    print("local-cap-enforced")
PYMEM
  chmod +x "$fakebin/shellcheck"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/good.sh"
  if ( ulimit -v 12582912 ) 2>/dev/null; then
    out=$(PATH="$fakebin:$PATH" FM_LINT_REQUIRE_BOUNDS=0 "$LINT" "$tmp/good.sh" 2>&1) \
      || fail "local lint did not enforce its default cap"$'\n'"$out"
    assert_contains "$out" "local-cap-enforced" "root never checked its inherited memory cap"
    cat > "$fakebin/getconf" <<'SHMEM'
#!/usr/bin/env bash
case "$1" in _PHYS_PAGES) printf '1048576\n' ;; PAGE_SIZE) printf '4096\n' ;; esac
SHMEM
    chmod +x "$fakebin/getconf"
    out=$(PATH="$fakebin:$PATH" FM_LINT_REQUIRE_BOUNDS=0 "$LINT" "$tmp/good.sh" 2>&1) \
      || fail "lint failed with a smaller physical memory budget"$'\n'"$out"
    assert_contains "$out" "local address-space cap 3145728 KiB" "local ceiling did not scale to physical memory"
    # The governor admitted the lint before it acquired the host lock. The
    # current memory budget may have shrunk by the time the lock is free.
    printf '%s\n' '{"hardware":{"memory":4294967296,"cores":4},"sample":{"available":2147483648}}' > "$tmp/host.json"
    out=$(PATH="$fakebin:$PATH" FM_USAGE_PROFILE=occasional FM_GOVERNOR_DIR="$tmp/pool" \
      FM_GOVERNOR_FIXTURE="$tmp/host.json" FM_GOVERNOR_LINT_STAGE="$LINT" FM_GOVERNOR_UNIT=fixture \
      FM_LINT_REQUIRE_BOUNDS=0 "$LINT" "$tmp/good.sh" 2>&1) || fail "lint with reserved memory failed: $out"
    assert_contains "$out" "local address-space cap 1048576 KiB" "lint ignored the owner's reserve"
    printf '%s\n' '{"hardware":{"memory":4294967296,"cores":4},"sample":{"available":805306368}}' > "$tmp/host.json"
    out=$(PATH="$fakebin:$PATH" FM_USAGE_PROFILE=occasional FM_GOVERNOR_DIR="$tmp/pool" \
      FM_GOVERNOR_FIXTURE="$tmp/host.json" FM_GOVERNOR_LINT_STAGE="$LINT" FM_GOVERNOR_UNIT=fixture \
      FM_LINT_REQUIRE_BOUNDS=0 "$LINT" "$tmp/good.sh" 2>&1) && rc=0 || rc=$?
    [ "$rc" = 75 ] || fail "a lint below the memory reserve must defer: $out"
    rc=0
    rm -f -- "$fakebin/getconf"
    out=$(PATH="$fakebin:$PATH" FM_LINT_REQUIRE_BOUNDS=0 FM_LINT_LOCAL_MEMORY_KIB=16777216 \
      "$LINT" "$tmp/good.sh" 2>&1) \
      || fail "an oversized local setting raised the root's cap"$'\n'"$out"
    assert_contains "$out" "local-cap-enforced" "oversized setting bypassed the root cap check"
    if fm_lint_bounds_supported; then
      out=$(PATH="$fakebin:$PATH" CI='' GITHUB_ACTIONS='' FM_LINT_REQUIRE_BOUNDS=1 \
        FM_LINT_ROOT_MEMORY_KIB=16777216 "$LINT" "$tmp/good.sh" 2>&1) \
        || fail "bounded local lint raised the root's cap"$'\n'"$out"
      assert_contains "$out" "local-cap-enforced" "bounded lint bypassed the root cap check"
    fi
  else
    # Do not claim a memory guarantee on a host that rejects the adapter.
    fm_lint_stub_shellcheck "$fakebin" "$tmp/stub.log"
    out=$(PATH="$fakebin:$PATH" FM_LINT_REQUIRE_BOUNDS=0 "$LINT" "$tmp/good.sh" 2>&1) \
      || fail "portable lock-only lint failed"$'\n'"$out"
    assert_contains "$out" "memory limit unavailable; using fast" "unsupported adapter did not select fast analysis"
  fi
  out=$(PATH="$fakebin:$PATH" FM_LINT_REQUIRE_BOUNDS=0 FM_LINT_LOCAL_MEMORY_KIB=invalid \
    "$LINT" "$tmp/good.sh" 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "invalid local memory cap accepted"
  pass "local memory protection is enforced or fast analysis is selected"
}

test_unavailable_memory_cap_defaults_to_fast() {
  local tmp fakebin out rc=0
  tmp=$(fm_test_tmproot fm-lint-no-memory-cap)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_shellcheck "$fakebin" "$tmp/args"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/good.sh"
  # shellcheck disable=SC2329 # Exported to the lint process.
  out=$(ulimit() { return 1; }; export -f ulimit
    PATH="$fakebin:$PATH" FM_TEST_MODE_LOG="$tmp/mode" FM_LINT_REQUIRE_BOUNDS=0 CI='' GITHUB_ACTIONS='' \
      "$LINT" "$tmp/good.sh" 2>&1) || fail "uncapped local lint failed"$'\n'"$out"
  assert_contains "$out" "memory limit unavailable; using fast" "missing fallback notice"
  [ "$(cat "$tmp/mode")" = off ] || fail "uncapped lint did not disable extended analysis"
  : > "$tmp/args"
  # shellcheck disable=SC2329 # Exported to the lint process.
  out=$(ulimit() { return 1; }; export -f ulimit
    PATH="$fakebin:$PATH" FM_LINT_REQUIRE_BOUNDS=0 CI=true "$LINT" "$tmp/good.sh" 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "uncapped full-only lint was not refused"
  [ ! -s "$tmp/args" ] || fail "full-only lint invoked ShellCheck without a cap"
  pass "unavailable limits select fast locally and refuse full-only lint"
}

test_host_lock_serializes_homes_and_worktrees() {
  local tmp fakebin lane pid_a pid_b
  tmp=$(fm_test_tmproot fm-lint-host-lock)
  mkdir -p "$tmp"
  fakebin=$(fm_fakebin "$tmp")
  cat > "$fakebin/shellcheck" <<'PYLOCK'
#!/usr/bin/env python3
import os
import sys
import time

if "--version" in sys.argv:
    print("version: 0.11.0")
    sys.exit(0)
with open(os.environ["FM_TEST_LOCK_LOG"], "a") as log:
    log.write(f"begin {os.environ['FM_TEST_LOCK_LANE']} {time.time()}\n")
time.sleep(0.2)
with open(os.environ["FM_TEST_LOCK_LOG"], "a") as log:
    log.write(f"end {os.environ['FM_TEST_LOCK_LANE']} {time.time()}\n")
PYLOCK
  chmod +x "$fakebin/shellcheck"
  for lane in a b; do
    mkdir -p "$tmp/$lane/bin" "$tmp/$lane/tmp"
    cp "$LINT" "$tmp/$lane/bin/fm-lint.sh"
    printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/$lane/good.sh"
  done
  # Different checkouts, homes and TMPDIR must still meet at the same lock.
  PATH="$fakebin:$PATH" FM_TEST_LOCK_LOG="$tmp/events" FM_TEST_LOCK_LANE=a \
    FM_HOME="$tmp/a" TMPDIR="$tmp/a/tmp" FM_LINT_SKIP_HOST_LOCK=0 \
    bash "$tmp/a/bin/fm-lint.sh" --jobs 2 "$tmp/a/good.sh" "$tmp/a/good.sh" > "$tmp/a/out" 2>&1 &
  pid_a=$!
  PATH="$fakebin:$PATH" FM_TEST_LOCK_LOG="$tmp/events" FM_TEST_LOCK_LANE=b \
    FM_HOME="$tmp/b" TMPDIR="$tmp/b/tmp" FM_LINT_SKIP_HOST_LOCK=0 \
    bash "$tmp/b/bin/fm-lint.sh" --jobs 2 "$tmp/b/good.sh" "$tmp/b/good.sh" > "$tmp/b/out" 2>&1 &
  pid_b=$!
  wait "$pid_a" || fail "first host-locked lint failed"
  wait "$pid_b" || fail "second host-locked lint failed"
  python3 - "$tmp/events" <<'PYLOCK' || fail "host-locked lints overlapped"
import sys
from pathlib import Path

events = [line.split() for line in Path(sys.argv[1]).read_text().splitlines()]
assert [event[0] for event in events] == ["begin", "end"] * 4, events
lanes = [event[1] for event in events]
assert lanes in (["a"] * 4 + ["b"] * 4, ["b"] * 4 + ["a"] * 4), events
assert [float(event[2]) for event in events] == sorted(float(event[2]) for event in events)
PYLOCK
  grep -q 'skip: FM_LINT_SKIP_HOST_LOCK=1' "$tmp/a/out" "$tmp/b/out" \
    || fail "waiting lint omitted the one-line bypass instruction"
  pass "host lock serializes ShellCheck across homes, worktrees and internal workers"
}

test_worker_trees_stop_on_signal() {
  local tmp fakebin fixture jobs telemetry lint_tmp pid_file out_file telemetry_file
  local parent_pid shellcheck_pid i parent_rc survivor
  tmp=$(fm_test_tmproot fm-lint-signal)
  mkdir -p "$tmp"
  fakebin=$(fm_fakebin "$tmp")
  fixture="$tmp/good.sh"
  cat > "$fixture" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${1:-ok}"
SH
  cat > "$fakebin/shellcheck" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
  printf 'ShellCheck - shell script analysis tool\nversion: 0.11.0\n'
  exit 0
fi
printf '%s\n' "$$" > "$FM_TEST_SHELLCHECK_PID"
trap 'exit 143' HUP INT TERM
while :; do
  sleep 1
done
SH
  chmod +x "$fakebin/shellcheck"

  for jobs in 1 2; do
    for telemetry in off on; do
      lint_tmp="$tmp/lint-$jobs-$telemetry"
      pid_file="$tmp/shellcheck-$jobs-$telemetry.pid"
      out_file="$tmp/output-$jobs-$telemetry"
      telemetry_file=
      mkdir -p "$lint_tmp"
      if [ "$telemetry" = on ]; then
        telemetry_file="$tmp/telemetry-$jobs.tsv"
      fi
      PATH="$fakebin:$PATH" TMPDIR="$lint_tmp" FM_LINT_JOBS="$jobs" \
        FM_LINT_TELEMETRY="$telemetry_file" FM_TEST_SHELLCHECK_PID="$pid_file" \
        "$LINT" "$fixture" > "$out_file" 2>&1 &
      parent_pid=$!
      i=0
      while [ "$i" -lt 500 ] && [ ! -s "$pid_file" ]; do
        kill -0 "$parent_pid" 2>/dev/null || break
        sleep 0.01
        i=$((i + 1))
      done
      [ -s "$pid_file" ] || {
        kill -TERM "$parent_pid" 2>/dev/null || true
        wait "$parent_pid" 2>/dev/null || true
        fail "jobs=$jobs telemetry=$telemetry did not start ShellCheck"
      }
      shellcheck_pid=$(cat "$pid_file")
      kill -TERM "$parent_pid" 2>/dev/null \
        || fail "jobs=$jobs telemetry=$telemetry parent could not be interrupted"
      parent_rc=0
      wait "$parent_pid" 2>/dev/null || parent_rc=$?
      survivor=0
      i=0
      while [ "$i" -lt 100 ] && kill -0 "$shellcheck_pid" 2>/dev/null; do
        sleep 0.01
        i=$((i + 1))
      done
      if kill -0 "$shellcheck_pid" 2>/dev/null; then
        survivor=1
        kill -KILL "$shellcheck_pid" 2>/dev/null || true
      fi
      [ "$parent_rc" -eq 143 ] \
        || fail "jobs=$jobs telemetry=$telemetry signal exit was $parent_rc, expected 143"
      [ "$survivor" -eq 0 ] \
        || fail "jobs=$jobs telemetry=$telemetry left ShellCheck running"
      [ -z "$(find "$lint_tmp" -mindepth 1 -maxdepth 1 -name 'fm-lint.*' -print -quit)" ] \
        || fail "jobs=$jobs telemetry=$telemetry left temporary worker state"
    done
  done
  pass "jobs=1 and jobs=2 stop complete worker trees with and without telemetry"
}

test_root_deadline_names_the_root_and_reaps_the_tree() {
  if ! fm_lint_bounds_supported; then
    pass "SKIP (host cannot enforce the bounded envelope): root deadline kill check"
    return
  fi
  local tmp fakebin stub_log telemetry roots_log out rc
  local blocker ok sentinel_pid child_pid_file stub_pid_file child_pid stub_pid
  tmp=$(fm_test_tmproot fm-lint-bound-deadline)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_reactive_shellcheck "$fakebin"
  stub_log="$tmp/stub.log"
  telemetry="$tmp/lint.tsv"
  roots_log="$tmp/lint.roots.tsv"
  child_pid_file="$tmp/child.pid"
  stub_pid_file="$tmp/stub.pid"
  blocker="$tmp/blocker.sh"
  ok="$tmp/ok.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$blocker"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$ok"

  sleep 300 &
  sentinel_pid=$!
  rc=0
  out=$(PATH="$fakebin:$PATH" FM_LINT_JOBS=1 \
    FM_LINT_REQUIRE_BOUNDS=1 \
    FM_LINT_ROOT_SECONDS=1 FM_LINT_ROOT_GRACE=1 \
    FM_TEST_STUB_LOG="$stub_log" FM_TEST_CHILD_PID="$child_pid_file" \
    FM_TEST_STUB_PID="$stub_pid_file" FM_TEST_BLOCK_SECS=300 \
    "$LINT" --telemetry "$telemetry" "$ok" "$blocker" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a root pinned at the wall deadline unexpectedly passed"
  assert_contains "$out" "blocker.sh" "the timed-out root was not named"
  assert_contains "$out" "reason=timeout" "the timed-out root was not reported as a timeout"
  kill -0 "$sentinel_pid" 2>/dev/null \
    || fail "the lint deadline killed an unrelated sentinel process"
  kill -KILL "$sentinel_pid" 2>/dev/null || true
  wait "$sentinel_pid" 2>/dev/null || true
  if [ -s "$child_pid_file" ]; then
    child_pid=$(cat "$child_pid_file")
    kill -0 "$child_pid" 2>/dev/null \
      && fail "the blocked root's child survived the deadline kill"
  else
    fail "the blocked root never recorded its child pid"
  fi
  if [ -s "$stub_pid_file" ]; then
    stub_pid=$(cat "$stub_pid_file")
    kill -0 "$stub_pid" 2>/dev/null \
      && fail "the blocked root's ShellCheck process survived the deadline kill"
  else
    fail "the blocked root never recorded its ShellCheck pid"
  fi
  [ -f "$roots_log" ] || fail "the run kept no retained per-root sidecar"
  awk -F '\t' '$1 == "end" && $3 ~ /ok\.sh$/ && $10 == "ok" { found=1 } END { exit !found }' \
    "$roots_log" || fail "the sidecar lost the completed root's ok record"
  awk -F '\t' '$1 == "end" && $3 ~ /blocker\.sh$/ && $10 == "timeout" { found=1 } END { exit !found }' \
    "$roots_log" || fail "the sidecar did not record the timed-out root by name"
  pass "a root pinned at the wall deadline fails by name, reaps its tree, and leaves the sentinel alive"
}

test_root_memory_limit_reports_a_named_death() {
  if ! fm_lint_bounds_supported; then
    pass "SKIP (host cannot enforce the bounded envelope): memory-limit death check"
    return
  fi
  local tmp fakebin stub_log telemetry roots_log out rc hoarder ok
  local sentinel_pid
  tmp=$(fm_test_tmproot fm-lint-bound-memory)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_reactive_shellcheck "$fakebin"
  stub_log="$tmp/stub.log"
  telemetry="$tmp/lint.tsv"
  roots_log="$tmp/lint.roots.tsv"
  hoarder="$tmp/hoarder.sh"
  ok="$tmp/ok.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$hoarder"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$ok"

  # Control: with no memory limit the same allocator succeeds, so a memory
  # death below can only come from the enforced cap.
  rc=0
  out=$(PATH="$fakebin:$PATH" FM_LINT_JOBS=1 \
    FM_TEST_STUB_LOG="$stub_log" \
    "$LINT" --telemetry "$tmp/control.tsv" "$ok" "$hoarder" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "the allocator failed without any memory limit"$'\n'"$out"
  grep -q $'^meta\tbounds_enforced\t0$' "$tmp/control.roots.tsv" \
    || fail "the control run was not unbounded"
  awk -F '\t' '$1 == "end" && $3 ~ /hoarder\.sh$/ && $10 == "ok" { found=1 } END { exit !found }' \
    "$tmp/control.roots.tsv" || fail "the uncapped allocator root did not complete ok"

  # The hoarder stub allocates 512 MiB; under a 256 MiB address-space limit
  # the allocator is refused and the run must name the root, not survive.
  sleep 300 &
  sentinel_pid=$!
  rc=0
  out=$(PATH="$fakebin:$PATH" FM_LINT_JOBS=1 \
    FM_LINT_REQUIRE_BOUNDS=1 FM_LINT_ROOT_MEMORY_KIB=262144 \
    FM_TEST_STUB_LOG="$stub_log" \
    "$LINT" --telemetry "$telemetry" "$ok" "$hoarder" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a root killed by its memory limit unexpectedly passed"
  assert_contains "$out" "hoarder.sh" "the memory-limited root was not named"
  assert_contains "$out" "reason=memory" "the memory-limit death was not classified as memory"
  kill -0 "$sentinel_pid" 2>/dev/null \
    || fail "the memory-limit kill took an unrelated sentinel process with it"
  kill -KILL "$sentinel_pid" 2>/dev/null || true
  wait "$sentinel_pid" 2>/dev/null || true
  awk -F '\t' '$1 == "end" && $3 ~ /hoarder\.sh$/ && $10 == "memory" { found=1 } END { exit !found }' \
    "$roots_log" || fail "the sidecar did not record the memory-limited root by name"
  awk -F '\t' '$1 == "end" && $3 ~ /ok\.sh$/ && $10 == "ok" { found=1 } END { exit !found }' \
    "$roots_log" || fail "the sidecar lost the clean root's record"
  pass "a root refused by its enforced memory limit fails by name with a memory reason"
}

test_memory_failure_retries_without_external_sources() {
  local tmp fakebin fixture out rc log rss_kib require_bounds=0 mode
  local -a modes=(0)
  if fm_lint_bounds_supported; then
    require_bounds=1
    modes=(1 0)
  fi
  tmp=$(fm_test_tmproot fm-lint-memory-fallback)
  fakebin=$(fm_fakebin "$tmp")
  fixture="$tmp/teardown.sh"
  log="$tmp/flags.log"
  printf '#!/usr/bin/env bash\n# shellcheck source=lib.sh\nexit 0\n' > "$fixture"
  cat > "$fakebin/shellcheck" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf 'ShellCheck - shell script analysis tool\nversion: 0.11.0\n'
  exit 0
fi
follow=no
exclude=none
while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
  case "$1" in
    --external-sources) follow=yes ;;
    --exclude=*) exclude=${1#--exclude=} ;;
  esac
  shift
done
shift
printf '%s\t%s\n' "$follow" "$exclude" >> "$FM_TEST_FALLBACK_LOG"
if [ "$follow" = yes ]; then
  printf 'shellcheck: Heap exhausted;\n' >&2
  exit 251
fi
exit 0
SH
  chmod +x "$fakebin/shellcheck"

  for mode in "${modes[@]}"; do
    : > "$log"
    rc=0
    out=$(PATH="$fakebin:$PATH" FM_LINT_JOBS=1 FM_LINT_REQUIRE_BOUNDS="$mode" \
      FM_TEST_FALLBACK_LOG="$log" "$LINT" --fast --telemetry "$tmp/pass.$mode.tsv" "$fixture" 2>&1) || rc=$?
    [ "$rc" -eq 0 ] || fail "a clean no-source fallback did not pass (bounded=$mode)"$'\n'"$out"
    assert_grep $'source_directives\t1' "$tmp/pass.$mode.tsv" "telemetry lost the root's source directive"
    assert_grep $'source_followed_directives\t0' "$tmp/pass.$mode.tsv" \
      "telemetry counted a source directive that the passing fallback did not follow"
    [ "$(cat "$log")" = "$(printf 'yes\tnone\nno\tSC1091,SC2034,SC2153,SC2329')" ] \
      || fail "the memory failure did not retry without external sources and exclude only cross-file codes"$'\n'"$(cat "$log")"
    assert_contains "$out" "hit the memory ceiling with --external-sources (reason=memory rc=251)" \
      "the fallback was not identified in the output"
    assert_contains "$out" "fallback passed with cross-file codes excluded (SC1091,SC2034,SC2153,SC2329)" \
      "the narrower fallback result was not disclosed"
    awk -F '\t' '$1 == "end" && $3 ~ /teardown\.sh$/ && $9 == 0 && $10 == "memory-fallback" { found=1 } END { exit !found }' \
      "$tmp/pass.$mode.roots.tsv" || fail "the clean fallback was not recorded distinctly"
    rss_kib=$(awk -F '\t' '$1 == "end" && $3 ~ /teardown\.sh$/ { print $11 }' "$tmp/pass.$mode.roots.tsv")
    if [ "$mode" -eq 1 ]; then
      assert_grep $'meta\tbounds_enforced\t1' "$tmp/pass.$mode.roots.tsv" \
        "the bounded fallback did not enforce bounds"
      if [ -x /usr/bin/time ]; then
        case "$rss_kib" in ''|*[!0-9]*) fail "the fallback attempts lost per-root RSS reporting: $rss_kib" ;; esac
      else
        [ "$rss_kib" = unavailable ] || fail "RSS claimed without /usr/bin/time: $rss_kib"
      fi
    else
      assert_grep $'meta\tbounds_enforced\t0' "$tmp/pass.$mode.roots.tsv" \
        "the unbounded fallback unexpectedly enforced bounds"
      [ "$rss_kib" = unavailable ] || fail "the unbounded fallback unexpectedly reported RSS: $rss_kib"
    fi
  done

  if ! pinned_ready; then
    pass "SKIP (ShellCheck $REQUIRED not resolved): real fallback finding check"
    return
  fi
  local real_shellcheck
  real_shellcheck=$(command -v shellcheck)
  cat > "$fakebin/shellcheck" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  exec "$FM_REAL_SHELLCHECK" "$@"
fi
for arg in "$@"; do
  if [ "$arg" = --external-sources ]; then
    printf 'shellcheck: Heap exhausted;\n' >&2
    exit 251
  fi
done
exec "$FM_REAL_SHELLCHECK" "$@"
SH
  chmod +x "$fakebin/shellcheck"
  # shellcheck disable=SC2016 # The fixture intentionally contains an unexpanded parameter.
  printf '#!/usr/bin/env bash\nx=$1\nprintf "%%s\\n" $x\n' > "$fixture"
  rc=0
  out=$(PATH="$fakebin:$PATH" FM_REAL_SHELLCHECK="$real_shellcheck" \
    FM_LINT_JOBS=1 FM_LINT_REQUIRE_BOUNDS="$require_bounds" \
    "$LINT" --fast --telemetry "$tmp/finding.tsv" "$fixture" 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "a real ShellCheck finding in the fallback did not fail lint (exit $rc)"$'\n'"$out"
  assert_contains "$out" "fallback reason=findings rc=1" \
    "the fallback finding was not identified"
  assert_contains "$out" "SC2086" "the real fallback finding was not reported"
  awk -F '\t' '$1 == "end" && $3 ~ /teardown\.sh$/ && $9 == 1 && $10 == "findings" { found=1 } END { exit !found }' \
    "$tmp/finding.roots.tsv" || fail "the fallback finding was not recorded as a failure"
  pass "memory failures retry without source following, exclude cross-file codes, and preserve a real fallback finding"
}

test_local_memory_failure_retries_without_extended_analysis() {
  if ! ( ulimit -v 1572864 ) 2>/dev/null || ! pinned_ready; then
    pass "SKIP (local address-space cap or pinned ShellCheck unavailable): extended-analysis retry"
    return
  fi
  local tmp fakebin fixture real_shellcheck log out rc
  tmp=$(fm_test_tmproot fm-lint-dataflow-fallback)
  fakebin=$(fm_fakebin "$tmp")
  fixture="$tmp/root.sh"
  log="$tmp/attempts"
  real_shellcheck=$(command -v shellcheck)
  cat > "$fakebin/shellcheck" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  exec "$FM_REAL_SHELLCHECK" "$@"
fi
printf '%s\n' "$*" >> "$FM_TEST_ATTEMPT_LOG"
for arg in "$@"; do
  if [ "$arg" = --extended-analysis=false ]; then
    exec "$FM_REAL_SHELLCHECK" "$@"
  fi
done
printf 'shellcheck: Heap exhausted;\n' >&2
exit 251
SH
  chmod +x "$fakebin/shellcheck"
  printf '#!/usr/bin/env bash\nshared_value=ok\n' > "$tmp/library.sh"
  cat > "$fixture" <<SH
#!/usr/bin/env bash
. "$tmp/library.sh"
printf '%s\n' "\$shared_value"
SH

  out=$(PATH="$fakebin:$PATH" FM_REAL_SHELLCHECK="$real_shellcheck" \
    FM_TEST_ATTEMPT_LOG="$log" FM_LINT_REQUIRE_BOUNDS=0 CI='' GITHUB_ACTIONS='' \
    "$LINT" --telemetry "$tmp/pass.tsv" "$fixture" 2>&1) \
    || fail "the local extended-analysis retry did not pass"$'\n'"$out"
  [ "$(cat "$log")" = "$(printf '%s\n' "--norc --external-sources -- $fixture" \
    "--norc --external-sources --extended-analysis=false -- $fixture")" ] \
    || fail "the local retry changed source or diagnostic flags, or attempted the root more than twice"
  assert_contains "$out" "fallback passed with extended analysis disabled" "reduced coverage was not reported"
  awk -F '\t' '$1 == "end" && $9 == 0 && $10 == "memory-fallback" && $12 == 1 { found=1 }
    END { exit !found }' "$tmp/pass.roots.tsv" || fail "the sidecar lost the source-aware fallback result"

  # A finding from the real analyzer in the retry still fails the root.
  # shellcheck disable=SC2016 # The variable must reach the fixture literally.
  printf '%s\n' 'printf "%s\n" $shared_value' >> "$fixture"
  rc=0
  out=$(PATH="$fakebin:$PATH" FM_REAL_SHELLCHECK="$real_shellcheck" \
    FM_TEST_ATTEMPT_LOG="$log" FM_LINT_REQUIRE_BOUNDS=0 CI='' GITHUB_ACTIONS='' \
    "$LINT" "$fixture" 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "the local retry hid a real finding (exit $rc)"$'\n'"$out"
  assert_contains "$out" "SC2086" "the local retry lost a real diagnostic"
  pass "local memory failures disable dataflow for one retry while preserving sources and findings"
}

# A root that still exhausts the ceiling without extended analysis retries
# once more without --external-sources, as the fast path does.
test_local_memory_failure_then_drops_external_sources() {
  if ! ( ulimit -v 1572864 ) 2>/dev/null || ! pinned_ready; then
    pass "SKIP (local address-space cap or pinned ShellCheck unavailable): source-free retry"
    return
  fi
  local tmp fakebin fixture real_shellcheck log out
  tmp=$(fm_test_tmproot fm-lint-source-fallback)
  fakebin=$(fm_fakebin "$tmp")
  fixture="$tmp/root.sh"
  log="$tmp/attempts"
  real_shellcheck=$(command -v shellcheck)
  cat > "$fakebin/shellcheck" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  exec "$FM_REAL_SHELLCHECK" "$@"
fi
printf '%s\n' "$*" >> "$FM_TEST_ATTEMPT_LOG"
for arg in "$@"; do
  if [ "$arg" = --external-sources ]; then
    printf 'shellcheck: Heap exhausted;\n' >&2
    exit 251
  fi
done
exec "$FM_REAL_SHELLCHECK" "$@"
SH
  chmod +x "$fakebin/shellcheck"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" ok\n' > "$fixture"
  out=$(PATH="$fakebin:$PATH" FM_REAL_SHELLCHECK="$real_shellcheck" \
    FM_TEST_ATTEMPT_LOG="$log" FM_LINT_REQUIRE_BOUNDS=0 CI='' GITHUB_ACTIONS='' \
    "$LINT" --telemetry "$tmp/pass.tsv" "$fixture" 2>&1) \
    || fail "the source-free retry did not pass"$'\n'"$out"
  [ "$(sed -n 3p "$log")" = "--norc --extended-analysis=false --exclude=$(sed -n 's/^LOCAL_NOX_EXCLUDE=//p' "$LINT") -- $fixture" ] &&
    [ "$(wc -l < "$log" | tr -d ' ')" = 3 ] \
    || fail "the third attempt did not drop only --external-sources: $(cat "$log")"
  assert_contains "$out" "fallback passed with extended analysis disabled and cross-file codes excluded" \
    "the reduced coverage was not reported"
  awk -F '\t' '$1 == "end" && $9 == 0 && $10 == "memory-fallback" && $12 == 0 { found=1 }
    END { exit !found }' "$tmp/pass.roots.tsv" || fail "the sidecar lost the source-free fallback result"
  pass "a root over the ceiling without extended analysis retries once more without external sources"
}

test_memory_fallback_spends_only_the_remaining_root_deadline() {
  if ! fm_lint_bounds_supported; then
    pass "SKIP (host cannot enforce the bounded envelope): fallback deadline check"
    return
  fi
  local tmp fakebin fixture log out rc duration_ms
  tmp=$(fm_test_tmproot fm-lint-fallback-deadline)
  fakebin=$(fm_fakebin "$tmp")
  fixture="$tmp/teardown.sh"
  log="$tmp/attempts.log"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fixture"
  cat > "$fakebin/shellcheck" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf 'ShellCheck - shell script analysis tool\nversion: 0.11.0\n'
  exit 0
fi
for arg in "$@"; do
  if [ "$arg" = --external-sources ]; then
    printf 'follow\n' >> "$FM_TEST_ATTEMPT_LOG"
    sleep "$FM_TEST_FIRST_SECS"
    printf 'shellcheck: Heap exhausted;\n' >&2
    exit 251
  fi
done
printf 'fallback\n' >> "$FM_TEST_ATTEMPT_LOG"
sleep 60
exit 0
SH
  chmod +x "$fakebin/shellcheck"

  # A 3s first attempt leaves about 3s of the 6s deadline, so the retry is
  # killed there; a fresh deadline would let the root run for about 9s.
  : > "$log"
  rc=0
  out=$(PATH="$fakebin:$PATH" FM_LINT_JOBS=1 FM_LINT_REQUIRE_BOUNDS=1 CI=true FM_LINT_ROOT_MEMORY_KIB=1572864 \
    FM_LINT_ROOT_SECONDS=6 FM_LINT_ROOT_GRACE=1 \
    FM_TEST_ATTEMPT_LOG="$log" FM_TEST_FIRST_SECS=3 \
    "$LINT" --telemetry "$tmp/partial.tsv" "$fixture" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a fallback cut off by the root deadline unexpectedly passed"
  [ "$(cat "$log")" = "$(printf 'follow\nfallback')" ] \
    || fail "the root did not retry once with its remaining time"$'\n'"$(cat "$log")"
  assert_contains "$out" "fallback reason=timeout" \
    "the fallback was not stopped by the root's remaining deadline"$'\n'"$out"
  duration_ms=$(awk -F '\t' '$1 == "end" && $3 ~ /teardown\.sh$/ { print $8 }' "$tmp/partial.roots.tsv")
  [ "$duration_ms" -lt 7000 ] \
    || fail "the first attempt and fallback together exceeded the root deadline plus grace: ${duration_ms}ms"

  # With under a second of the deadline left, no retry starts.
  : > "$log"
  rc=0
  out=$(PATH="$fakebin:$PATH" FM_LINT_JOBS=1 FM_LINT_REQUIRE_BOUNDS=1 CI=true FM_LINT_ROOT_MEMORY_KIB=1572864 \
    FM_LINT_ROOT_SECONDS=6 FM_LINT_ROOT_GRACE=1 \
    FM_TEST_ATTEMPT_LOG="$log" FM_TEST_FIRST_SECS=5.2 \
    "$LINT" --telemetry "$tmp/spent.tsv" "$fixture" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a memory failure with no deadline left unexpectedly passed"
  [ "$(cat "$log")" = follow ] \
    || fail "a fallback started with no time left in the root deadline"$'\n'"$(cat "$log")"
  assert_contains "$out" "no time left in its 6s deadline to retry without --external-sources" \
    "the skipped fallback was not explained"$'\n'"$out"
  awk -F '\t' '$1 == "end" && $3 ~ /teardown\.sh$/ && $10 == "memory" && $12 == 1 { found=1 } END { exit !found }' \
    "$tmp/spent.roots.tsv" || fail "the unretried memory failure was not recorded as a source-following memory failure"
  pass "a memory fallback runs only within the time left in its root's original deadline"
}

test_memory_evidence_outranks_findings_and_signal_reasons() {
  local tmp fakebin roots_log out rc name reason bounded
  local -a roots modes
  tmp=$(fm_test_tmproot fm-lint-memory-evidence)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_reactive_shellcheck "$fakebin"
  roots=()
  for name in oom-exit1 oom-commit oom-heap oom-kill oom-text-findings; do
    printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/$name.sh"
    roots+=("$tmp/$name.sh")
  done
  modes=(0)
  if fm_lint_bounds_supported; then
    modes+=(1)
  fi

  # A memory death reports memory whether the runtime exits 1 with a
  # program-prefixed OOM error, exits with GHC's heap-exhaustion status, or is
  # SIGKILLed after printing OOM text; a findings root whose echoed source line
  # merely quotes "out of memory" stays findings.
  for bounded in "${modes[@]}"; do
    roots_log="$tmp/lint.$bounded.roots.tsv"
    rc=0
    if [ "$bounded" = 1 ]; then
      out=$(PATH="$fakebin:$PATH" FM_LINT_JOBS=1 FM_LINT_REQUIRE_BOUNDS=1 \
        "$LINT" --telemetry "$tmp/lint.$bounded.tsv" "${roots[@]}" 2>&1) || rc=$?
    else
      out=$(PATH="$fakebin:$PATH" FM_LINT_JOBS=1 \
        "$LINT" --telemetry "$tmp/lint.$bounded.tsv" "${roots[@]}" 2>&1) || rc=$?
    fi
    [ "$rc" -ne 0 ] || fail "memory deaths unexpectedly passed (bounded=$bounded)"
    for name in oom-exit1 oom-commit oom-heap oom-kill oom-text-findings; do
      reason=$(awk -F '\t' -v root="/$name.sh" \
        '$1 == "end" && substr($3, length($3) - length(root) + 1) == root { print $10 }' \
        "$roots_log")
      case "$name" in
        oom-text-findings)
          [ "$reason" = findings ] \
            || fail "$name was classified '$reason', expected findings (bounded=$bounded)"$'\n'"$out"
          ;;
        *)
          [ "$reason" = memory ] \
            || fail "$name was classified '$reason', expected memory (bounded=$bounded)"$'\n'"$out"
          ;;
      esac
    done
  done
  pass "explicit memory evidence outranks findings and signal reasons (modes: ${modes[*]})"
}

test_source_excerpt_with_oom_text_stays_findings() {
  if ! pinned_ready; then
    pass "SKIP (ShellCheck $REQUIRED not resolved): OOM-text source excerpt check"
    return
  fi
  local tmp fixture out rc reason
  tmp=$(fm_test_tmproot fm-lint-oom-text-excerpt)
  fixture="$tmp/excerpt.sh"
  # The finding's echoed source excerpt reads like a runtime OOM error; the
  # root still exits with ordinary findings and must be reported as findings.
  cat > "$fixture" <<'SH'
#!/usr/bin/env bash
x=$1
shellcheck: out of memory $x
SH
  rc=0
  out=$("$LINT" --telemetry "$tmp/lint.tsv" "$fixture" 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "a root with an ordinary finding exited $rc, expected 1"$'\n'"$out"
  assert_contains "$out" "shellcheck: out of memory" "the source excerpt was not echoed with the finding"
  assert_contains "$out" "SC2086" "the ordinary finding was not reported"
  reason=$(awk -F '\t' '$1 == "end" && $3 ~ /excerpt\.sh$/ { print $10 }' "$tmp/lint.roots.tsv")
  [ "$reason" = findings ] \
    || fail "a source excerpt quoting OOM text was classified '$reason', expected findings"$'\n'"$out"

  # A root whose path contains OOM words and cannot be opened fails with an
  # ordinary file error that names the path on stderr; it is an error, not a
  # memory death.
  rc=0
  out=$("$LINT" --telemetry "$tmp/missing.tsv" "$tmp/out of memory.sh" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a missing root unexpectedly passed"$'\n'"$out"
  assert_contains "$out" "out of memory.sh" "the missing root's file error did not name its path"
  reason=$(awk -F '\t' '$1 == "end" && $3 ~ /out of memory\.sh$/ { print $10 }' "$tmp/missing.roots.tsv")
  case "$reason" in
    error:*) ;;
    *) fail "a missing root named with OOM words was classified '$reason', expected error"$'\n'"$out" ;;
  esac
  pass "OOM words in a source excerpt or a root path never classify a root as memory"
}

test_require_bounds_refuses_when_enforcement_is_missing() {
  local tmp fakebin stub_log fixture out rc lone_dir
  tmp=$(fm_test_tmproot fm-lint-require-bounds)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_shellcheck "$fakebin" "$tmp/stub.log"
  stub_log="$tmp/stub.log"
  fixture="$tmp/clean.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fixture"

  # A script copied without its sibling watchdog library cannot enforce the
  # wall deadline, so a required-bounds run must refuse before ShellCheck.
  lone_dir="$tmp/lone"
  mkdir -p "$lone_dir"
  cp "$LINT" "$lone_dir/fm-lint.sh"
  chmod +x "$lone_dir/fm-lint.sh"
  rc=0
  out=$(PATH="$fakebin:$PATH" FM_LINT_REQUIRE_BOUNDS=1 \
    "$lone_dir/fm-lint.sh" "$fixture" 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "a watchdog-less run under REQUIRE_BOUNDS exited $rc, expected 2"
  assert_contains "$out" "fm-timeout-lib.sh" "the refusal did not name the missing watchdog library"
  assert_contains "$out" "refusing to lint uncapped" "the refusal did not explain itself"
  [ ! -s "$stub_log" ] \
    || fail "a watchdog-refused run still invoked ShellCheck"

  if ( ulimit -v 65536 ) 2>/dev/null; then
    # The host accepts the memory limit, so a required-bounds run proceeds and
    # still lints the root.
    rc=0
    out=$(PATH="$fakebin:$PATH" FM_LINT_REQUIRE_BOUNDS=1 \
      "$LINT" "$fixture" 2>&1) || rc=$?
    [ "$rc" -eq 0 ] || fail "an enforceable bounded run was refused"$'\n'"$out"
    [ -s "$stub_log" ] || fail "an enforceable bounded run never invoked ShellCheck"
  else
    # The host rejects the address-space limit outright (macOS), so the run
    # must refuse by name rather than lint uncapped.
    rc=0
    out=$(PATH="$fakebin:$PATH" FM_LINT_REQUIRE_BOUNDS=1 \
      "$LINT" "$fixture" 2>&1) || rc=$?
    [ "$rc" -eq 2 ] || fail "an unenforceable memory limit under REQUIRE_BOUNDS exited $rc, expected 2"
    assert_contains "$out" "FM_LINT_ROOT_MEMORY_KIB" \
      "the refusal did not name the unenforceable memory limit"
    assert_contains "$out" "refusing to lint uncapped" "the refusal did not explain itself"
    [ ! -s "$stub_log" ] \
      || fail "a bound-refused run still invoked ShellCheck"
  fi
  pass "FM_LINT_REQUIRE_BOUNDS refuses missing enforcement and proceeds when enforceable"
}

test_pinned_shellcheck_memory_limit() {
  if ! pinned_ready; then
    pass "SKIP (ShellCheck $REQUIRED not resolved): pinned memory-envelope check"
    return
  fi
  if ! fm_lint_bounds_supported; then
    pass "SKIP (host cannot enforce the bounded envelope): pinned memory-envelope check"
    return
  fi
  local tmp telemetry roots_log out rc fixture
  tmp=$(fm_test_tmproot fm-lint-pinned-memory)
  telemetry="$tmp/lint.tsv"
  roots_log="$tmp/lint.roots.tsv"
  fixture="$tmp/small.sh"
  printf '#!/usr/bin/env bash\nprintf ok\n' > "$fixture"

  # The pinned ShellCheck must start and lint under the configured memory
  # limit - this is what proves the address-space cap leaves GHC enough head
  # room instead of discovering the conflict mid-partition in CI.
  rc=0
  out=$(CI=true FM_LINT_REQUIRE_BOUNDS=1 "$LINT" \
    --telemetry "$telemetry" "$fixture" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "pinned ShellCheck did not lint under the default memory limit"$'\n'"$out"
  grep -q $'^meta\tbounds_enforced\t1$' "$roots_log" \
    || fail "the sidecar did not record enforced bounds"
  grep -q $'^meta\troot_memory_limit_kib\t12582912$' "$roots_log" \
    || fail "the sidecar did not record the applied memory limit"
  awk -F '\t' '$1 == "end" && $3 ~ /small\.sh$/ && $10 == "ok" { found=1 } END { exit !found }' \
    "$roots_log" || fail "the pinned root did not complete ok under the memory limit"

  # A limit below the pinned binary's own mapped size must bind the same
  # pinned root: it is refused or killed and named, never silently uncapped.
  # GHC shrinks its heap reservation to fit a larger cap, so a small file can
  # still lint under a few hundred MiB; only a cap under the binary itself
  # binds on every Linux architecture.
  rc=0
  out=$(FM_LINT_REQUIRE_BOUNDS=1 FM_LINT_ROOT_MEMORY_KIB=8192 \
    "$LINT" --telemetry "$tmp/tiny.tsv" "$fixture" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "pinned ShellCheck ignored an 8 MiB address-space limit"
  assert_contains "$out" "small.sh" "the memory-bound pinned root was not named"
  awk -F '\t' '$1 == "end" && $3 ~ /small\.sh$/ && $10 != "ok" && $10 != "findings" { found=1 } END { exit !found }' \
    "$tmp/tiny.roots.tsv" || fail "the over-limit pinned root was not recorded as an abnormal end"$'\n'"$out"
  pass "the pinned ShellCheck both respects and survives under the memory envelope"
}

test_sidecar_result_exit_reflects_final_status() {
  local tmp fakebin log telemetry roots_log out rc
  tmp=$(fm_test_tmproot fm-lint-sidecar-result)
  fakebin=$(fm_fakebin "$tmp")
  log="$tmp/shellcheck.log"
  telemetry="$tmp/lint.tsv"
  roots_log="$tmp/lint.roots.tsv"
  mkdir -p "$tmp/repo/bin/backends" "$tmp/repo/tests" "$tmp/repo/.github/workflows"
  cp "$LINT" "$tmp/repo/bin/fm-lint.sh"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$tmp/repo/bin/fm-timeout-lib.sh"
  cat > "$tmp/repo/bin/fm-lint-workflows.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$tmp/repo/bin/backends/noop.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$tmp/repo/tests/noop.test.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  printf '#!/usr/bin/env bash\nbd close fm-example\n' > "$tmp/repo/bin/direct-beads.sh"
  chmod +x "$tmp/repo/bin/fm-lint.sh" "$tmp/repo/bin/fm-lint-workflows.sh"
  fm_lint_stub_shellcheck "$fakebin" "$log"

  # Every ShellCheck root passes, then the backend-purity check fails the run:
  # the retained records must carry that final status, not the clean lint exit.
  rc=0
  out=$(cd "$tmp/repo" && CI=true PATH="$fakebin:$PATH" \
    "$tmp/repo/bin/fm-lint.sh" --telemetry "$telemetry" 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "a backend-purity failure did not fail the lint run (exit $rc)"$'\n'"$out"
  assert_contains "$out" "direct Beads CLI invocation bypasses tasks-axi" \
    "the run did not report its backend-purity failure"
  grep -q $'^meta\tresult_exit\t1$' "$roots_log" \
    || fail "the sidecar recorded the pre-check status instead of the final exit"
  grep -q $'^result_exit\t1$' "$telemetry" \
    || fail "telemetry recorded the pre-check status instead of the final exit"
  pass "the roots sidecar and telemetry record the run's final exit status"
}

test_roots_sidecar_records_per_root_lifecycle() {
  local tmp fakebin stub_log telemetry roots_log out rc
  local alpha beta gamma
  tmp=$(fm_test_tmproot fm-lint-roots-log)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_shellcheck "$fakebin" "$tmp/stub.log"
  stub_log="$tmp/stub.log"
  telemetry="$tmp/lint.tsv"
  roots_log="$tmp/lint.roots.tsv"
  alpha="$tmp/alpha.sh"; beta="$tmp/beta.sh"; gamma="$tmp/gamma.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$alpha"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$beta"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$gamma"

  rc=0
  out=$(PATH="$fakebin:$PATH" FM_TEST_STUB_LOG="$stub_log" \
    "$LINT" --telemetry "$telemetry" "$alpha" "$beta" "$gamma" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "a clean bounded run failed"$'\n'"$out"
  [ -f "$roots_log" ] || fail "the run wrote no per-root sidecar beside telemetry"
  grep -q $'^format\tfm-lint-roots-v1$' "$roots_log" \
    || fail "the sidecar is missing its format header"
  grep -q $'^meta\tbounds_enforced\t0$' "$roots_log" \
    || fail "the sidecar did not record the unenforced bounds state"
  grep -q $'^meta\ttiming_mechanism\tnone$' "$roots_log" \
    || fail "the sidecar did not record the timing mechanism"
  grep -q $'^meta\troot_deadline_seconds\tunbounded$' "$roots_log" \
    || fail "the sidecar did not record the unbounded deadline state"
  local expected_memory=unknown
  if ( ulimit -v 12582912 ) 2>/dev/null; then
    expected_memory=$(awk -F '\t' '$1 == "meta" && $2 == "root_memory_limit_kib" {print $3}' "$roots_log")
    case "$expected_memory" in ''|0|*[!0-9]*) fail "missing local memory limit" ;; esac
    [ "$expected_memory" -le 12582912 ] || fail "local memory limit exceeds its ceiling"
  fi
  grep -q "$(printf 'meta\troot_memory_limit_kib\t%s$' "$expected_memory")" "$roots_log" \
    || fail "the sidecar did not record the local memory protection state"
  grep -q $'^meta\troots_completed\t3$' "$roots_log" \
    || fail "the sidecar did not count three completed roots"
  [ "$(grep -c '^begin' "$roots_log")" -eq 3 ] \
    || fail "the sidecar did not log a begin record per root"
  [ "$(awk -F '\t' '$1 == "end" && $10 == "ok" { n++ } END { print n + 0 }' "$roots_log")" -eq 3 ] \
    || fail "the sidecar did not log an ok end record per root"
  [ "$(awk -F '\t' '$1 == "end" && ($8 == "" || $8 !~ /^[0-9]+$/) { n++ } END { print n + 0 }' "$roots_log")" -eq 0 ] \
    || fail "an end record is missing its exit status"
  pass "the retained sidecar records each root's lifecycle with a mode, reason, and duration"
}

test_seeded_module_boundary_parity() {
  if ! pinned_ready; then
    pass "SKIP (ShellCheck $REQUIRED not resolved): seeded source-boundary parity check"
    return
  fi
  local tmp adapter dispatcher dep owner test_root out rc
  tmp=$(fm_test_tmproot fm-lint-parity)
  adapter="$tmp/adapter.sh"
  dispatcher="$tmp/dispatcher.sh"
  dep="$tmp/owner-dep.sh"
  owner="$tmp/owner.sh"
  test_root="$tmp/test-local.sh"

  cat > "$adapter" <<'SH'
#!/usr/bin/env bash
adapter_bad() {
  rm $1
}
SH
  cat > "$dispatcher" <<SH
#!/usr/bin/env bash
# shellcheck source=/dev/null
. "$adapter"
dispatcher_bad() {
  local a= b=
  printf '%s\n' "\$a\$b"
}
SH
  cat > "$dep" <<'SH'
#!/usr/bin/env bash
owner_dependency_value=ok
SH
  cat > "$owner" <<SH
#!/usr/bin/env bash
# shellcheck source=$dep
. "$dep"
owner_bad() {
  printf '%s\n' "\$owner_dependency_value"
  cd "\$1"
}
SH
  cat > "$test_root" <<SH
#!/usr/bin/env bash
# shellcheck source=/dev/null
. "$owner"
test_local_bad() {
  local output=\$(printf ok)
  printf '%s\n' "\$output"
}
SH

  rc=0
  out=$(FM_LINT_JOBS=2 "$LINT" "$dispatcher" "$adapter" "$owner" "$test_root" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "seeded module-boundary defects unexpectedly passed"
  assert_contains "$out" "SC1007" "representative dispatcher defect was hidden"
  assert_contains "$out" "SC2086" "representative canonical adapter defect was hidden"
  assert_contains "$out" "SC2164" "representative production-owner defect was hidden"
  assert_contains "$out" "SC2155" "representative test-local defect was hidden"
  assert_not_contains "$out" "SC2154" "the production owner lost source-aware dependency context"
  [ "$(printf '%s\n' "$out" | grep -Fc 'SC2086 (info)')" -eq 1 ] \
    || fail "the dispatcher boundary re-imported the adapter diagnostic"
  [ "$(printf '%s\n' "$out" | grep -Fc 'SC2164 (warning)')" -eq 1 ] \
    || fail "the test boundary re-imported the production-owner diagnostic"
  pass "seeded dispatcher, adapter, production-owner, and test-local diagnostics preserve parity"
}

test_local_delivery_selects_only_its_own_delta() {
  local tmp repo meta base selected remote job path
  tmp=$(fm_test_tmproot fm-local-checks)
  repo="$tmp/task copy"
  meta="$tmp/state/fixture.meta"
  mkdir -p "$tmp/state" "$tmp/main" "$repo/bin" "$repo/tests"
  git init -q -b main --separate-git-dir="$tmp/main/.git" "$repo" || fail 'initialize landing history'
  cp "$ROOT/bin/fm-lint.sh" "$ROOT/bin/fm-local-branch-lib.sh" "$ROOT/bin/fm-test-run.sh" \
    "$ROOT/bin/fm_test_selection.py" "$ROOT/bin/fm_test_slots.py" "$ROOT/bin/fm-timeout-lib.sh" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$ROOT/tests/fm-test-home.sh" "$repo/tests/"
  printf '#!/usr/bin/env bash\n:\n' >"$repo/tests/fm-brief.test.sh"
  cp "$repo/tests/fm-brief.test.sh" "$repo/tests/fm-daemon.test.sh"
  git -C "$repo" add . || fail 'stage shared fixture'
  git -C "$repo" -c user.name=t -c user.email=t@example.invalid commit -qm shared || fail 'commit shared fixture'
  git -C "$repo" update-ref refs/remotes/origin/main HEAD
  printf '# private landing history\n' >>"$repo/tests/fm-daemon.test.sh"
  git -C "$repo" -c user.name=t -c user.email=t@example.invalid commit -qam landing || fail 'commit landing fixture'
  base=$(git -C "$repo" rev-parse HEAD)
  git -C "$repo" checkout -qb fm/fixture || fail 'create task fixture'
  printf '# task change\n' >>"$repo/tests/fm-brief.test.sh"
  git -C "$repo" -c user.name=t -c user.email=t@example.invalid commit -qam task || fail 'commit task fixture'
  printf 'kind=ship\nmode=local-only\nworktree=%s\nproject=%s\nbranch=fm/fixture\n' "$repo" "$tmp/main" >"$meta"
  local -x FM_STATE_OVERRIDE="$tmp/state" FM_LOAD_ROOT_TASK=fixture FM_TASK_ID='' FM_TEST_PUBLISH=0
  local -x CI=false GITHUB_ACTIONS=false FM_LINT_REMOTE=0 FM_LINT_RECEIVED_BASE=''
  selected=$(bash "$repo/bin/fm-lint.sh" --list-files) || fail 'list local lint'
  [ "$selected" = tests/fm-brief.test.sh ] || fail "inherited unrelated local history: $selected"
  remote=$(FM_LOAD_ROOT_TASK='' FM_LINT_RECEIVED_BASE="$base" bash "$repo/bin/fm-lint.sh" --list-files)
  [ "$remote" = "$selected" ] || fail "remote pinned a different delta: $remote"
  remote=$(FM_LOAD_ROOT_TASK='' FM_LINT_RECEIVED_BASE="$(git -C "$repo" rev-parse HEAD)" bash "$repo/bin/fm-lint.sh" --list-files)
  assert_contains "$remote" tests/fm-daemon.test.sh 'remote trusted an unrelated pin'
  printf '#!/usr/bin/env bash\n:\n' >"$repo/tests/fm-new.test.sh"
  selected=$(bash "$repo/bin/fm-lint.sh" --list-files) || fail 'list new lint root'
  assert_contains "$selected" tests/fm-new.test.sh 'new local root missing'
  selected=$(bash "$repo/bin/fm-test-run.sh" --list --changed) || fail 'list task tests'
  assert_contains "$selected" tests/fm-brief.test.sh 'task test missing'
  assert_contains "$selected" tests/fm-new.test.sh 'new task test missing'
  assert_not_contains "$selected" tests/fm-daemon.test.sh 'unrelated history selected tests'
  # A watcher's durable job has no worker environment. Even a shell wrapping
  # both tools must select the same roots as the assigned checkout.
  mkdir -p "$tmp/state/fixture.jobs"
  job="$tmp/state/fixture.jobs/wrapped.json"
  jq -n --arg cwd "$repo" '{state:"starting",scope:"fixture",cwd:$cwd,env:{},
    argv:["bash","-ec","bash bin/fm-lint.sh --fast --list-files && bash bin/fm-test-run.sh --list --changed"]}' >"$job"
  env -u FM_LOAD_ROOT_TASK -u FM_TASK_ID FM_USAGE_PROFILE=off FM_TASK_JOB_SCOPE=fixture \
    FM_DIAGNOSTICS=0 python3 -B "$ROOT/bin/fm-task-job.py" --run "$job" || fail 'run wrapped checks'
  [ "$(jq -r .state "$job")" = 'done' ] || fail "wrapped checks did not finish: $(cat "${job%.json}.log")"
  selected=$(cat "${job%.json}.log")
  assert_not_contains "$selected" tests/fm-daemon.test.sh 'wrapped checks inherited unrelated landing history'
  for path in tests/fm-brief.test.sh tests/fm-new.test.sh; do
    [ "$(printf '%s\n' "$selected" | grep -Fcx "$path")" = 2 ] || fail "missing wrapped lint or test root $path: $selected"
  done
  selected=$(bash "$repo/bin/fm-test-run.sh" --list --changed --base origin/main) || fail 'explicit base'
  assert_contains "$selected" tests/fm-daemon.test.sh 'explicit base was overwritten'
  selected=$(bash "$repo/bin/fm-test-run.sh" --publish --list --changed) || fail 'publication selection'
  assert_contains "$selected" tests/fm-daemon.test.sh 'publication used local landing base'
  selected=$(FM_TEST_PUBLISH=1 bash "$repo/bin/fm-lint.sh" --list-files)
  assert_contains "$selected" tests/fm-daemon.test.sh 'publication lint used local landing base'
  selected=$(FM_TASK_ID=another bash "$repo/bin/fm-lint.sh" --list-files)
  assert_contains "$selected" tests/fm-daemon.test.sh 'unrelated task changed the base'
  printf 'worktree=%s\n' "$tmp/other" >>"$meta"
  selected=$(bash "$repo/bin/fm-lint.sh" --list-files)
  assert_contains "$selected" tests/fm-daemon.test.sh 'mismatched checkout changed the base'
  pass "verified local tasks select their landing delta, including new files, while publication and explicit bases retain coverage"
}

case "${FM_TEST_ONLY:-}" in
  local-task-base) test_local_delivery_selects_only_its_own_delta; exit $? ;;
  remote-lint) test_remote_test_host_lints_and_falls_back; exit $? ;;
esac
test_local_delivery_selects_only_its_own_delta
test_help_reports_the_complete_interface
test_list_files_reports_the_shell_inventory
test_canonical_partitions_preserve_full_lint
test_fast_mode_disables_extended_analysis
test_clean_result_is_reused_until_its_inputs_change
test_ci_defaults_to_full_analysis
test_ci_rejects_explicit_fast_mode
test_fast_mode_catches_a_real_lint_defect
test_remote_test_host_lints_and_falls_back
test_pins_an_explicit_version
test_installer_retries_transient_download_failure
test_installer_selects_platform_archive_url_and_checksum
test_installer_rejects_wrong_checksum
test_installer_falls_back_to_shasum
test_installer_prefers_sha256sum_over_shasum
test_installer_rejects_unsupported_platform
test_missing_shellcheck_fails_closed
test_rejects_wrong_shellcheck_version
test_catches_a_real_lint_defect
test_rejects_direct_beads_cli_invocations
test_rejects_direct_beads_cli_in_explicit_core_path
test_ignores_ambient_shellcheck_opts
test_clean_fixture_passes
test_jobs_are_deterministic_and_complete
test_local_full_sources_address_space
test_local_memory_cap
test_unavailable_memory_cap_defaults_to_fast
test_host_lock_serializes_homes_and_worktrees
test_worker_trees_stop_on_signal
test_root_deadline_names_the_root_and_reaps_the_tree
test_root_memory_limit_reports_a_named_death
test_memory_failure_retries_without_external_sources
test_local_memory_failure_retries_without_extended_analysis
test_local_memory_failure_then_drops_external_sources
test_memory_fallback_spends_only_the_remaining_root_deadline
test_memory_evidence_outranks_findings_and_signal_reasons
test_source_excerpt_with_oom_text_stays_findings
test_require_bounds_refuses_when_enforcement_is_missing
test_pinned_shellcheck_memory_limit
test_sidecar_result_exit_reflects_final_status
test_roots_sidecar_records_per_root_lifecycle
test_seeded_module_boundary_parity
test_changed_mode_lints_only_the_changed_file
test_ci_forces_full_lint_even_with_empty_diff
test_main_branch_forces_full_lint
test_explicit_path_bypasses_changed_logic
test_zero_changed_files_exits_clean
test_list_files_respects_changed_mode
test_changed_mode_drops_external_sources_and_excludes_cross_file_codes
test_changed_mode_invokes_shellcheck_once_per_root
test_ci_keeps_external_sources_without_local_exclusions
test_main_branch_keeps_external_sources
test_merge_base_less_keeps_external_sources
test_explicit_path_keeps_external_sources
test_fast_mode_on_a_local_branch_keeps_source_following
test_changed_mode_hides_cross_file_codes_that_ci_still_sees
