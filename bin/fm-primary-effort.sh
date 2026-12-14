#!/usr/bin/env bash
# Prepare project-local launch settings for a Firstmate primary.
#
# Usage: fm-primary-effort.sh <home> [<checkout>] [--settings-only]
#
# config/primary-effort holds one level (low|medium|high|xhigh) for the home's
# primary. Only the automatic relay passed it on the command line, so any other
# start (reboot, Herdr pane restore, `claude --resume`, by hand) fell back to
# the harness's global default. Both harnesses read project-local settings at
# every start and resume. Claude backgrounds unfinished Bash after at most
# five seconds. Codex already yields exec_command within 30 seconds but needs
# its empty polls capped.
# A restored or hand-started Claude primary may start with a plain `claude`,
# so the compaction settings fm-primary-launch.sh passes also live here (the
# relay owns context). Its permission mode stays a launch flag: Claude did not
# apply a bypass defaultMode from these settings to the 9 Dec relayed primary.
# Other keys are kept. An absent or invalid effort leaves the effort alone.
# Linked worker checkouts stand down; marked secondmate homes are primaries.
set -eu

home=${1:?usage: fm-primary-effort.sh <home>}
root=${2:-$home}
# shellcheck source=bin/fm-primary-scope-lib.sh
. "${BASH_SOURCE[0]%/*}/fm-primary-scope-lib.sh"
fm_primary_root_matches "$root" || exit 0

config=${FM_CONFIG_OVERRIDE:-$home/config}
# Older updaters already call the refreshed helper after advancing the
# checkout. Apply the new bundle here on that first upgrade as well.
if [ "${3:-}" != --settings-only ] && [ -f "$root/bin/fm-config-defaults.py" ]; then
  python3 -I "$root/bin/fm-config-defaults.py" "$root" "$config" || true
fi
cfg=$config/primary-effort
level=
[ ! -f "$cfg" ] || read -r level _ <"$cfg" || true
case "$level" in
low | medium | high | xhigh) ;;
*) level= ;;
esac

mkdir -p "$root/.claude" "$root/.codex"

# Claude: merge into the project-local settings.
rc=0
python3 -I - "$root/.claude/settings.local.json" "$level" <<'PY' || rc=$?
import json, os, sys, tempfile
path, level = sys.argv[1:3]
data = {}
if os.path.exists(path):
    with open(path) as f:
        data = json.load(f)
env = data.get("env", {})
cap = {key: "5000" for key in ("BASH_DEFAULT_TIMEOUT_MS", "BASH_MAX_TIMEOUT_MS")}
if env.get("CLAUDE_CODE_DISABLE_BACKGROUND_TASKS") == "1" or os.environ.get("CLAUDE_CODE_DISABLE_BACKGROUND_TASKS") == "1":
    print("BOOTSTRAP_INFO: Claude background tasks are disabled; a long Bash command may be stopped at the foreground limit.", file=sys.stderr)
want = dict(data)
want["env"] = {**env, **cap}
want["env"].setdefault("DISABLE_AUTO_COMPACT", "1")
want.setdefault("autoCompactEnabled", False)
if level:
    want["effortLevel"] = level
if want == data:
    sys.exit(0)
data = want
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path))
try:
    with os.fdopen(fd, "w") as f:
        json.dump(data, f, indent=2)
        f.write("\n")
    os.replace(tmp, path)
finally:
    if os.path.exists(tmp):
        os.unlink(tmp)
print("BOOTSTRAP_INFO: prepared primary launch settings in %s" % path)
PY
if [ "$rc" -ne 0 ]; then
  echo "BOOTSTRAP_INFO: could not prepare primary settings in $root/.claude/settings.local.json" >&2
fi

# Codex: replace or insert only top-level keys, before the first table.
# The primary runs like its workers, without the sandbox or the approval
# reviewer (captain, 8 Dec 2026): under on-request every command outside the
# workspace waited for a review that reread the conversation. It is not charged
# to the usage limit, but it delayed every such command of the primary.
# An explicit project choice is kept.
toml=$root/.codex/config.toml
tmp=$(mktemp "$root/.codex/.config.toml.XXXXXX")
trap 'rm -f -- "$tmp"' EXIT
input=$toml
[ -f "$input" ] || input=/dev/null
awk -v level="$level" '
  function insert_missing() {
    if (!cap++) print "background_terminal_max_timeout = 30000"
    if (level != "" && !effort++) print "model_reasoning_effort = \"" level "\""
    if (!approval++) print "approval_policy = \"never\""
    if (!sandbox++) print "sandbox_mode = \"danger-full-access\""
  }
  !intable && /^[[:space:]]*\[/ { insert_missing(); intable = 1 }
  !intable && /^[[:space:]]*approval_policy[[:space:]]*=/ { approval++ }
  !intable && /^[[:space:]]*sandbox_mode[[:space:]]*=/ { sandbox++ }
  !intable && /^[[:space:]]*background_terminal_max_timeout[[:space:]]*=/ {
    if (!cap++) print "background_terminal_max_timeout = 30000"
    next
  }
  !intable && level != "" && /^[[:space:]]*model_reasoning_effort[[:space:]]*=/ {
    if (!effort++) print "model_reasoning_effort = \"" level "\""
    next
  }
  { print }
  END { if (!intable) insert_missing() }
' "$input" >"$tmp"
if ! cmp -s "$tmp" "$toml"; then
  mv "$tmp" "$toml"
  echo "BOOTSTRAP_INFO: prepared primary launch settings in $toml"
fi
exit "$rc"
