#!/usr/bin/env bash
# Single owner of a ship task's mode-specific "Definition of done" block and of
# the named-head reachability gate that accepts a ship `done:` claim.
# Sourced by bin/fm-brief.sh, which renders it into a generated ship brief, and by
# bin/fm-promote.sh, which renders it into the ship instructions a promoted scout
# receives. Both paths must hand the worker the same contract: a promoted
# no-mistakes worker that never received the ask-user escalation rule or the
# `--yes` ban is the exact delivery hole this single owner exists to close.
# fm_dod_block <no-mistakes|direct-PR|local-only> <task-id> [branch] [<forge>]
# prints the block on stdout with no trailing blank line. The caller validates the
# mode; an unknown mode is refused rather than silently rendered as the pipeline
# contract.
# The optional third argument is the task's full ship-branch name (a project's
# registered prefix may replace the legacy `fm/` one); it defaults to `fm/<task-id>`
# and is the immutable task branch rendered in every delivery contract.
# The optional fifth argument is the task's base branch from bin/fm-brief.sh
# --base-branch; empty means the repository default. A named base is the branch
# the worker starts from, never pushes to, and targets with its pull request, and
# fm_base_branch_valid refuses it where no pull request carries the work.
# The optional sixth argument is the task's recorded upstream consent for a
# firstmate-repository contribution (bin/fm-role-lib.sh owns the boundary): a
# captain-approved <host>/<owner>/<repo> publication scope for this one task,
# rendered as an `upstream-consent=<scope>` suffix token on the Delivery
# contract line so brief, spawn record, and worker instructions agree.
# Callers of the gate are bin/fm-crew-state.sh (current-state done),
# bin/fm-pr-check.sh (PR registration), and bin/fm-inactive-reconcile.sh
# (secondmate ledger-first publish of a child done). A ship `done:` is not
# accepted while the named head exists only in the worker's disposable copy.
# The check tests that head, not whether some branch moved. In no-mistakes
# mode the pre-validation `done: {summary}` is the pipeline handoff and is
# not gated; only the later CI-ready `done: PR <url> checks green` is, or on a
# Gerrit project the later `done: PR <change url> published for review`. The
# named head is the worker copy's HEAD, except that a done naming the task's
# recorded pr= passes when the forge holds that head: a forge-reported
# pr_head= in no-mistakes mode, or a recorded merge
# (state/<id>.pr-poll-merge-notified). A push to Gerrit's refs/for/ leaves no
# ref a fetch can see, so a done naming a Gerrit change skips the remote-tracking
# reachability test entirely: it passes when that change is already the task's
# recorded pr=, which bin/fm-pr-check.sh writes only after this gate accepted it
# at arming, and otherwise only when a live read shows the change's current
# patch set carrying the worker copy's HEAD tree. A published-for-review report
# whose URL is not a canonical Gerrit change is refused outright. A squash is a new commit on the
# server's base, so the tree rather than the commit is what names the published
# content. In no-mistakes mode that live read is preceded by
# fm_dod_nm_custody_returned: a copy that publishes before recovering the
# pipeline's fix commits agrees with its own unfixed patch set, so the copy must
# also hold the result of a passed run. These live reads are the one check at the ready
# decision; a later rebase or patch set on the server does not revoke an armed
# task's done. Teardown's landed-work test remains the complete discard gate.
# The block opens with the fixed machine-readable "Delivery contract: mode=<mode>"
# line that bin/fm-spawn.sh checks a ship brief against; a forge=gerrit block
# appends " forge=gerrit shape=squash" to that line, and a forge=forgejo or
# forge=external block appends " forge=forgejo" or " forge=external". The "Ship branch: <branch>"
# line under it is machine-readable the same way: bin/fm-spawn.sh refuses a ship
# whose spawn-selected branch disagrees with it.
# forge is none|gerrit|forgejo|external and defaults to none;
# bin/fm-project-mode.sh's header owns what the registry binding means, and this
# file owns what each forge changes for a WORKER (docs/gerrit-forge-integration.md
# is the gerrit design and docs/external-review-forge.md the external one). In
# the Definition of done, forgejo changes only the CLI a direct-PR worker opens
# its pull request with: tea instead of gh-axi. A forge composes with
# the two modes that publish and is refused on local-only, which publishes
# nothing. On gerrit the worker publishes one squashed change with
# `gerrit-axi publish --squash` instead of opening a pull request: direct-PR does
# that straight away, and no-mistakes first runs the pipeline with its three
# forge-facing steps skipped and recovers the pipeline's own fix commits into its
# branch, because a passed run whose fixes stayed in the gate looks exactly like
# one whose fixes arrived and publishing it ships the unfixed code. Either mode's
# ready report is `done: PR <change url> published for review`; under
# no-mistakes a `note:` line listing each pipeline finding and its fix comes
# first, because the squash's description never shows the fix commits. A stack of
# changes is refused until it can be watched by its membership pinned when its
# watch is armed, because the merge poll watches one change. No contract here
# lets a worker submit, vote on, or abandon a change.
# On external a review tool uploads its own snapshot of the worker's commits,
# so the worker never pushes to publish: forge=external ships direct-PR only,
# its first rule forbids any push to the shared origin and any push of a
# task-prefixed branch, and its Definition of done appends the home's review
# tool instructions (config/external-review.md, read through
# bin/fm-external-review-lib.sh) verbatim. Its ready report is
# `done: review <url> uploaded for review`, accepted on the URL alone, or, when
# spawn recorded a personal backup remote, only once HEAD is on that remote's
# backup namespace.
# The two PR-based blocks require a non-draft pull request before the done
# report, read back from the forge; a lane that deliberately holds a draft
# declares a paused wait instead. bin/fm-pr-check.sh refuses to arm merge
# monitoring on a draft through the same reading bin/fm-pr-merge.sh uses.
# Every block that publishes through a push, a pull request, or the pipeline
# ends with fm_dod_path_unavailable_block: a higher-priority rule that forbids
# the block's path goes to firstmate under the `delivery-fallback` key, never
# to the captain as a delivery question.
# This file is the one owner of the no-mistakes `--intent` contract: only the
# brief's `## Captain's intent` subsection plus later captain words, never
# `## Firstmate spec` and never the worker's own tradeoffs.
# Author the subsection body and later relays as the actual words, without
# adding speaker labels or direct address: the heading supplies provenance and
# is not part of --intent. A legacy mixed Task instead marks each captain line
# with `[captain] `; the selector returns its words, not that metadata prefix.
# That selector skips fenced blocks and indented examples like the heading
# reader, so a quoted `Captain:` sample is never authorized intent.
# Previously stored speaker labels remain readable for compatibility only.
# Never scrub literal examples or other content the captain actually supplied.
# The string passed must be self-sufficient - it plus the codebase reconstructs
# roughly the same specification - so a report, decision, or PR the intent
# refers to is written into it as substance, never left as a pointer.
# bin/fm-brief.sh scaffolds those two `# Task` subsections; bin/fm-spawn.sh and
# bin/fm-promote.sh refuse leftover `{TASK}` / `{FIRSTMATE_SPEC}` placeholders
# and a `## Captain's intent` line opening with a Captain label or address
# through the helpers below. Other mentions of `--intent` point here rather than
# restating the rule.
# Every heredoc here stays outside a command substitution: `VAR=$(cat <<EOF ...)`
# breaks parsing of the whole file on Bash 3.2 (tests/fm-brief.test.sh).
# fm_brief_worker_role renders the task-specific part of the worker role:
# where the launch loaded worker/AGENTS.md from and the one task-owned steering
# inbox. bin/fm-spawn.sh is its one emitter, supplying it first in every task
# launch brief and never to a secondmate charter; the role itself lives in
# worker/AGENTS.md, which the launch hands to the harness natively.
# fm_ship_rule_one owns the mode-specific first ship safety rule shared by an
# ordinary ship brief and the durable contract written during scout promotion.
# It takes the same optional trailing forge argument, because the rule that keeps
# a worker off a remote is exactly the rule that changes when the forge does.

# shellcheck source=bin/fm-pr-lib.sh
. "$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)/fm-pr-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)/fm-classify-lib.sh"
# shellcheck source=bin/fm-nm-run-lib.sh
. "$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)/fm-nm-run-lib.sh"
# shellcheck source=bin/fm-brief-heading-lib.sh
. "$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)/fm-brief-heading-lib.sh"
# shellcheck source=bin/fm-external-review-lib.sh
. "$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)/fm-external-review-lib.sh"
# shellcheck source=bin/fm-local-review-lib.sh
. "$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)/fm-local-review-lib.sh"

# Requirements contract: the brief keeps the original intent and a numbered,
# verbatim copy of every nonempty intent line under ## Captain's requirements.
# fm-brief.sh --requirements <brief> prints that copy for insertion, without
# interpreting or shortening prose. Each line can contain multiple obligations;
# reviewers must check all of them against the original, never only the plan.
# data/<id>/acceptance.json lists one requirements row per original line,
# with the verbatim "text", "status" and "evidence" at the level requested.
# "fulfilled" records verification. An unfinished row stays "open"; legacy
# "deferred" rows also remain open regardless of any notice or receipt.
# A scout may use "open-in-owner" with "owner": <task id> and evidence of the
# partial study. Exactly one original owner requirement must carry the exact
# pair in "study_gaps": [{"task": <scout id>, "text": <scout requirement text>}].
# An open requirement in a queued or in-flight task accepts the partial link.
# A fulfilled owner requirement must also carry its own verification and the
# gap's "status": "resolved" and nonempty "evidence". Record that evidence
# with fm-resolve-study-gap.sh. The link survives completion of the owner.
# An owner can record just the open rows while working; the close gate still
# requires evidence for every numbered requirement when the owner finishes.
# A reassigned row has "target": <task id>; fm-reassign-requirement.sh marks
# the source brief and the gate verifies the destination brief carries the same
# scope; for a partial assignment, fulfilled evidence must cover the remainder.
# A scout with reassigned scope uses the same owner link for its study gap.
# Missing definitions on legacy briefs warn and continue only without study
# links. A gap on either side always requires a verifiable numbered brief.
fm_brief_requirements() {  # <brief>
  [ -f "$1" ] || { printf 'brief not found: %s\n' "$1" >&2; return 1; }
  fm_brief_source_validate "$1" || return 1
  fm_brief_task_heading_body "$1" "## Captain's intent" | awk '
    NF { sub(/\r$/, ""); printf "%d. %s\n", ++n, $0 }
  '
}

fm_dod_accept_requirements() {  # <brief> <acceptance.json> [kind]
  _fm_dod_requirements "$1" "$2" "${3:-}"
}

# A removed or renamed heading cannot turn a known link into a legacy task.
# Check structured fields, including repeated keys, without interpreting prose.
fm_dod_legacy_acceptance() {  # <acceptance.json>
  [ -e "$1" ] || [ -L "$1" ] || return 0
  if [ ! -f "$1" ] || [ -L "$1" ]; then
    echo 'requirements acceptance refused: cannot verify legacy acceptance'
    return 1
  fi
  python3 -I - "$1" <<'PY'
import json
import sys


def check(fields):
    for key, value in fields:
        if key == "study_gaps" or (key == "status" and value == "open-in-owner"):
            raise ValueError("study gaps require a verifiable numbered requirements section under # Task")
    return dict(fields)


try:
    with open(sys.argv[1], encoding="utf-8") as stream:
        json.load(stream, object_pairs_hook=check)
except (OSError, ValueError) as error:
    print(f"requirements acceptance refused: {error}")
    sys.exit(1)
PY
}

_fm_dod_requirements() {  # <brief> <acceptance> <kind> [owner scout-requirement evidence]
  local brief=$1 acceptance=$2 kind=${3:-} original listed reassigned home=${FM_HOME:-.}
  if ! fm_brief_task_heading_present "$brief" "## Captain's requirements"; then
    [ "$#" = 3 ] || { echo "cannot resolve a gap without numbered requirements" >&2; return 1; }
    fm_dod_legacy_acceptance "$acceptance" || return 1
    printf '%s\n' "warning: requirements list undefined in $brief; continuing legacy task" >&2
    return 0
  fi
  original=$(fm_brief_requirements "$brief") || return 1
  listed=$(fm_brief_task_heading_body "$brief" "## Captain's requirements")
  reassigned=$(fm_brief_task_heading_body "$brief" "## Reassigned requirements")
  FM_HOME="$home" FM_DATA_OVERRIDE="${FM_DATA_OVERRIDE:-${DATA:-$home/data}}" \
    FM_STATE_OVERRIDE="${FM_STATE_OVERRIDE:-${STATE:-$home/state}}" \
    FM_CONFIG_OVERRIDE="${FM_CONFIG_OVERRIDE:-$home/config}" \
    python3 - "$original" "$listed" "$acceptance" "${BASH_SOURCE[0]%/*}" "$brief" "$reassigned" "$kind" "${@:4}" <<'PYREQ'
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
original, listed, path, scripts, brief, reassigned, kind, *resolution = sys.argv[1:]
task = Path(brief).parent.name
data = Path(os.environ["FM_DATA_OVERRIDE"])


def numbered_requirements(original, listed):
    expected = original.splitlines()
    actual = [line for line in listed.splitlines() if line.strip()]
    if not expected or expected != actual:
        raise ValueError("numbered requirements must preserve every original intent line; regenerate with fm-brief.sh --requirements")
    return [line.split(". ", 1)[1] for line in expected]


def unique(fields):
    record = dict(fields)
    if len(fields) != len(record):
        raise ValueError("duplicate acceptance field")
    return record


def acceptance(raw):
    document = json.loads(raw.decode("utf-8"), object_pairs_hook=unique)
    rows = document["requirements"]
    if not isinstance(rows, list) or not all(isinstance(row, dict) for row in rows):
        raise ValueError("acceptance requirements must be an array of objects")
    return document


def nonempty(value):
    return isinstance(value, str) and bool(value.strip())


def task_id(value):
    return isinstance(value, str) and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]*", value)


def study_links(rows, owner):
    links = {}
    for entry in rows:
        gaps = entry.get("study_gaps", [])
        if not isinstance(gaps, list):
            raise ValueError("study_gaps must be an array")
        for gap in gaps:
            if (not isinstance(gap, dict) or not task_id(gap.get("task")) or gap["task"] == owner
                    or not nonempty(gap.get("text")) or len(gap["text"].splitlines()) != 1):
                raise ValueError("invalid study gap identity")
            key = gap["task"], gap["text"]
            if key in links:
                raise ValueError("ambiguous study gap")
            if set(gap) != {"task", "text"} and not (
                    set(gap) == {"task", "text", "status", "evidence"}
                    and gap["status"] == "resolved" and nonempty(gap["evidence"])):
                raise ValueError("invalid study gap resolution")
            links[key] = entry, gap
    return links


def linked_record(linked):
    if linked in records:
        return records[linked]
    folder = data / linked
    for name in ("brief.md", "acceptance.json"):
        if folder.is_symlink() or (folder / name).is_symlink() or not (folder / name).is_file():
            raise ValueError("study records must belong to this backlog")
    raw = (folder / "acceptance.json").read_bytes()
    document = acceptance(raw)
    result = subprocess.run(
        ["bash", "-c", r'''
. "$1/fm-tasks-axi-lib.sh"
. "$1/fm-backlog-transition-lib.sh"
. "$1/fm-dod-lib.sh"
# Retry one failed read inside the existing verification deadline. A
# missing row or the backend's timeout latch remains authoritative.
for attempt in 1 2; do
  if fm_backlog_row_probe "$FM_DATA_OVERRIDE" "$2"; then break; else rc=$?; fi
  [ "$FM_BACKLOG_ROW_RESULT" != not_found ] || exit 3
  [ "$FM_BACKLOG_ROW_SHOW_WEDGED" = 0 ] || exit 124
  case "$rc" in 124|137) exit 124 ;; 1|75) ;; *) exit 6 ;; esac
  [ "$attempt" = 1 ] && [ "$FM_BACKLOG_ROW_RESULT" = error ] || exit 75
done
case "${FM_BACKLOG_ROW_STATE%% *}" in
  queued|in_flight|done) ;;
  *) exit 4 ;;
esac
printf '%s\0%s\0' "${FM_BACKLOG_ROW_STATE%% *}" "$FM_BACKLOG_ROW_KIND"
fm_brief_requirements "$3" || exit 5
printf '\0'
fm_brief_task_heading_body "$3" "## Captain's requirements" || exit 5
''', "_", scripts, linked, str(folder / "brief.md")],
        capture_output=True, text=True, timeout=30,
    )
    if result.returncode:
        reason = {3: "task not found", 4: "ineligible task state", 5: "unverifiable brief",
                  6: "backlog unavailable", 75: "backlog read failed", 124: "backlog read timed out"}
        detail = reason.get(result.returncode, "verification unavailable")
        raise ValueError(f"cannot verify linked task {linked} in this backlog: {detail}")
    if folder.is_symlink() or (folder / "acceptance.json").is_symlink() or (folder / "acceptance.json").read_bytes() != raw:
        raise ValueError(f"acceptance for linked task {linked} changed during verification")
    state, role, source, requirements = result.stdout.split("\0", 3)
    records[linked] = state, role, numbered_requirements(source, requirements), document, raw
    return records[linked]


def save_proof(owner, document, raw):
    target = data / owner / "acceptance.json"
    with tempfile.NamedTemporaryFile("w", dir=target.parent, encoding="utf-8", delete=False) as pending:
        temporary = Path(pending.name)
        try:
            json.dump(document, pending, ensure_ascii=False, indent=2, allow_nan=False)
            pending.write("\n")
            pending.flush()
            os.fsync(pending.fileno())
            if (target.parent.is_symlink() or target.is_symlink() or target.read_bytes() != raw
                    or Path(path).parent.is_symlink() or Path(path).is_symlink()
                    or Path(path).read_bytes() != child_raw):
                raise ValueError("study records changed during resolution")
            os.replace(temporary, target)
            # The watcher tests the scout's data directory when deciding
            # whether a refused close needs another review. Only a newly
            # published proof changes that input. Leave all holds intact.
            os.utime(Path(path).parent, follow_symlinks=False)
        finally:
            temporary.unlink(missing_ok=True)


def check_study_owner(number, row):
    owner = row.get("owner")
    if kind != "scout" or not task_id(owner) or owner == task or expected.count(row["text"]) != 1:
        raise ValueError(f"requirement {number}: a study gap needs a separate owner and unique scout text")
    if resolution and (owner != resolution[0] or not nonempty(resolution[2])):
        raise ValueError("resolution needs the recorded owner and nonempty gap evidence")
    state, _, texts, document, raw = linked_record(owner)
    owner_rows = document["requirements"]
    match = study_links(owner_rows, owner).get((task, row["text"]))
    if (not match or texts.count(match[0].get("text")) != 1 or
            sum(entry.get("text") == match[0]["text"] for entry in owner_rows) != 1):
        raise ValueError(f"requirement {number}: owner {owner} must record this study gap on one original requirement")
    entry, gap = match
    if entry.get("status") == "open" and state != "done" and "status" not in gap and not resolution:
        return
    if entry.get("status") != "fulfilled" or not nonempty(entry.get("evidence")):
        raise ValueError(f"requirement {number}: the study owner requirement needs verification")
    if gap.get("status") == "resolved":
        if resolution and gap["evidence"] != resolution[2]:
            raise ValueError("study gap already resolved with different evidence")
        return
    if not resolution:
        raise ValueError(f"requirement {number}: unresolved study gap; use fm-resolve-study-gap.sh {owner} {task} {number} --evidence TEXT")
    gap.update(status="resolved", evidence=resolution[2])
    save_proof(owner, document, raw)


try:
    records = {}
    expected = numbered_requirements(original, listed)
    assignments = {}
    for entry in reassigned.splitlines():
        if not entry.strip():
            continue
        match = re.fullmatch(r"([1-9][0-9]*)\. ([A-Za-z0-9][A-Za-z0-9_.-]*) (.+)", entry)
        if not match:
            raise ValueError("invalid reassignment entry")
        number, target, scope = int(match.group(1)), match.group(2), match.group(3)
        if number > len(expected) or target == task:
            raise ValueError("invalid reassignment number or destination")
        target_brief = Path(brief).resolve().parent / ("reassignment-destination-" + target + ".md")
        if not target_brief.is_file():
            target_brief = Path(os.environ["FM_DATA_OVERRIDE"]) / target / "brief.md"
        requirement = expected[number - 1]
        if scope not in requirement or scope not in target_brief.read_text(encoding="utf-8"):
            raise ValueError(f"requirement {number}: destination brief does not carry the reassigned scope")
        item = (target, scope == requirement, scope)
        if item in assignments.get(number, []):
            raise ValueError(f"requirement {number}: duplicate reassignment")
        assignments.setdefault(number, []).append(item)
    child_raw = Path(path).read_bytes()
    rows = acceptance(child_raw)["requirements"]
    if len(rows) != len(expected):
        raise ValueError("acceptance must cover every numbered requirement")
    links = study_links(rows, task)
    if resolution:
        selected = int(resolution[1])
        if not 1 <= selected <= len(expected) or rows[selected - 1].get("status") != "open-in-owner":
            raise ValueError("select an original scout requirement marked open-in-owner")
        if any(row.get("text") != text for row, text in zip(rows, expected)):
            raise ValueError("scout acceptance text differs from original")
    for number, (text, row) in enumerate(zip(expected, rows), 1):
        if resolution and number != selected:
            continue
        if row.get("text") != text:
            raise ValueError(f"requirement {number}: acceptance text differs from original")
        status = row.get("status")
        if status not in ("fulfilled", "reassigned", "open-in-owner"):
            raise ValueError(f"requirement {number}: still open; record verification at the requested level")
        if not nonempty(row.get("evidence")):
            raise ValueError(f"requirement {number}: verification evidence missing")
        if status == "open-in-owner":
            check_study_owner(number, row)
        elif kind == "scout" and number in assignments:
            raise ValueError(f"requirement {number}: record reassigned study scope on an open owner requirement")
        elif status == "reassigned":
            if assignments.get(number) != [(row.get("target"), True, text)]:
                raise ValueError(f"requirement {number}: reassignment missing or differs from brief")
        elif number in assignments and any(item[1] for item in assignments[number]):
            raise ValueError(f"requirement {number}: acceptance does not match reassignment")
    if resolution:
        print(f"resolved study gap: {task} requirement {selected} in {resolution[0]}")
    else:
        for (scout, text), (entry, gap) in links.items():
            if (entry.get("status") != "fulfilled" or gap.get("status") != "resolved"
                    or expected.count(entry["text"]) != 1):
                raise ValueError(f"unresolved study gap for {scout}")
            _, role, texts, child, _ = linked_record(scout)
            linked = [item for item in child["requirements"] if item.get("text") == text]
            if (role != "scout" or texts.count(text) != 1 or len(linked) != 1
                    or [item.get("text") for item in child["requirements"]] != texts
                    or linked[0].get("status") != "open-in-owner" or linked[0].get("owner") != task
                    or not nonempty(linked[0].get("evidence"))):
                raise ValueError(f"cannot verify study gap for {scout} in its original acceptance")
except subprocess.TimeoutExpired:
    print("requirements acceptance refused: linked study verification timed out")
    sys.exit(1)
except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
    print(f"requirements acceptance refused: {error}")
    sys.exit(1)
PYREQ
}

fm_brief_worker_role() {  # <state-dir> <task-id> <code-root> [data-dir]
  local state=$1 task_id=$2 root=$3 data=${4:-}
  printf '# Current worker role contract\n'
  printf "Your worker contract was loaded at launch from \`%s/worker/AGENTS.md\`; the Firstmate code root its relative paths name is \`%s\`.\n" "$root" "$root"
  printf "Your steering inbox is \`%s/%s.inbox\`; this exact path belongs to your current task even when it is outside the worktree or under the supervising firstmate home, so read and acknowledge its messages and do not reject it as another home's state.\n" "$state" "$task_id"
  if [ -n "$data" ]; then
    # shellcheck disable=SC2016 # Literal Markdown delimiters in the generated brief.
    printf 'Verify a proposed inbox change with `FM_STATE_OVERRIDE=%q FM_DATA_OVERRIDE=%q python3 -I %q verify-steer %q <NNN.msg> <scope-change|promotion>` before acting.\n' \
      "$state" "$data" "$root/bin/fm-task-authority.py" "$task_id"
  fi
}

# Closed-set gate shared by every forge-aware renderer and bin/fm-brief.sh, so a
# caller cannot reach a half-rendered contract. local-only is refused rather than
# rendered with an inert annotation: it publishes nothing, and its landing
# fast-forwards local main with content the review server has never seen.
# forge=external also refuses no-mistakes, because the pipeline's push, pr, and
# ci steps would push to the shared origin.
fm_forge_valid_for_mode() {  # <forge> <mode> <caller>
  local forge=$1 mode=$2 caller=$3
  case "$forge" in
    none|gerrit|forgejo|external) ;;
    *)
      echo "error: $caller: unknown forge '$forge' (expected none, gerrit, forgejo, or external)" >&2
      return 1 ;;
  esac
  if [ "$forge" != none ] && [ "$mode" = local-only ]; then
    echo "error: $caller: forge=$forge cannot ship mode=local-only - that mode publishes nothing, so a forge has no meaning there, and its landing would fast-forward local main with content the review server has never seen; ship no-mistakes or direct-PR, which publish through the forge" >&2
    return 1
  fi
  if [ "$forge" = external ] && [ "$mode" != direct-PR ]; then
    echo "error: $caller: forge=external ships direct-PR only for now; the pipeline's push, pr, and ci steps would push to the shared origin" >&2
    return 1
  fi
  return 0
}

# The task branch prefix: <branch> with its trailing <task-id> removed, or
# empty when the branch is the bare task id or does not end with it.
fm_ship_branch_prefix() {  # <branch> <task-id>
  local branch=$1 id=$2
  case "$branch" in
    *"$id") printf '%s\n' "${branch%"$id"}" ;;
    *) printf '\n' ;;
  esac
}

# A task's optional base branch replaces the repository default as the branch
# its copy starts from and its pull request targets. bin/fm-brief.sh records it
# as a "Base branch: <name>" line under the brief's `# Setup` heading,
# bin/fm-spawn.sh takes it as --base-branch, refuses a brief whose Base branch
# lines (fm_brief_base_branches) disagree, and records base_branch= in the task
# metadata, and every later consumer reads that metadata field. It is
# refused on local-only, whose landing fast-forwards local main, and on a Gerrit
# forge, whose publish path targets the change's own branch.
fm_base_branch_valid() {  # <base> <mode> <forge> <caller>
  local base=$1 mode=$2 forge=$3 caller=$4
  [ -n "$base" ] || return 0
  if [ "${base#-}" != "$base" ] || ! git check-ref-format --branch "$base" >/dev/null 2>&1; then
    echo "error: $caller: base branch '$base' is not a valid git branch name" >&2
    return 1
  fi
  if [ "$mode" = local-only ]; then
    echo "error: $caller: a base branch cannot ship mode=local-only, whose landing fast-forwards local main; ship no-mistakes or direct-PR, which open a pull request against the base" >&2
    return 1
  fi
  if [ "$forge" != none ]; then
    echo "error: $caller: a base branch is not supported on forge=$forge" >&2
    return 1
  fi
  return 0
}

# Print the value of every "Base branch: <name>" line that directly follows the
# base-variant Setup sentence bin/fm-brief.sh writes; return 1 when there is
# none. Any other "Base branch:" line is prose and ignored.
fm_brief_base_branches() {  # <brief>
  awk '
    setup && sub(/^Base branch: /, "") { print; n++ }
    { setup = /^You are in a disposable git worktree of .*, at a detached HEAD on a clean copy of its base branch\.$/ }
    END { exit !n }
  ' "$1"
}

fm_ship_rule_one() {  # <no-mistakes|direct-PR|local-only> <task-id> [branch] [<forge>] [<base>]
  local mode=$1 id=$2 forge=${4:-none} base=${5:-}
  local branch=${3:-fm/$id} target='the default branch'
  fm_forge_valid_for_mode "$forge" "$mode" fm_ship_rule_one || return 1
  fm_base_branch_valid "$base" "$mode" "$forge" fm_ship_rule_one || return 1
  [ -z "$base" ] || target="the base branch \`$base\` or the default branch"
  if [ "$forge" = gerrit ]; then
    printf '%s\n' "1. Never push with git and never create a change except through the one \`gerrit-axi publish --squash\` your Definition of done names. Never run \`gerrit-axi submit\`, never vote or review a change by any path, including \`gerrit review\` or a label option on a push, and never abandon one: a human reviewer approves and submits it on the server."
    return 0
  fi
  if [ "$forge" = external ]; then
    local prefix prefixed=''
    prefix=$(fm_ship_branch_prefix "$branch" "$id")
    [ -z "$prefix" ] || prefixed=" or any \`$prefix\`-prefixed branch"
    fm_external_review_backup || return 1
    printf '%s' "1. Never push to \`origin\`, or to any remote whose URL is the project's shared server, and never push your \`$branch\` branch$prefixed to any remote. The review tool named in your Definition of done uploads its own snapshot, so publishing needs no push. Never approve, merge, or move the review past the stopping point your Definition of done names; a human does that."
    if [ -n "$FM_REVIEW_BACKUP_REMOTE" ]; then
      printf ' %s' "The one push you may make is a durable copy to the personal backup remote \`$FM_REVIEW_BACKUP_REMOTE\`: \`git push $FM_REVIEW_BACKUP_REMOTE HEAD:refs/heads/$FM_REVIEW_BACKUP_PREFIX$id\`."
    fi
    printf '\n'
    return 0
  fi
  case "$mode" in
    direct-PR)
      printf '%s\n' "1. Never push to $target (push only your \`$branch\` branch). Never merge a PR."
      ;;
    local-only)
      printf '%s\n' "1. Never push to any remote and never open a PR. Work only on your \`$branch\` branch; firstmate handles the merge into local \`main\`."
      ;;
    no-mistakes)
      printf '%s\n' "1. Never push to $target. Never merge a PR."
      ;;
    *)
      echo "error: fm_ship_rule_one: unknown delivery mode '$mode'" >&2
      return 1
      ;;
  esac
}

# Return 0 when a Task subsection still contains its scaffold
# placeholder on a line of its own. A missing file and legacy briefs carry no such placeholders.
fm_brief_task_placeholders_present() {  # <file>
  local file=$1 intent spec
  [ -f "$file" ] || return 1
  intent=$(fm_brief_task_heading_body "$file" "## Captain's intent")
  spec=$(fm_brief_task_heading_body "$file" "## Firstmate spec")
  printf '%s\n' "$intent" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | grep -qxF '{TASK}' && return 0
  printf '%s\n' "$spec" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | grep -qxF '{FIRSTMATE_SPEC}' && return 0
  fm_brief_task_heading_body "$file" "## Captain's requirements" | grep -qF '{CAPTAIN_REQUIREMENTS}' && return 0
  return 1
}

# Print the words of every provenance-marked line in a legacy `# Task` body.
# The marker is read the way bin/fm-brief-heading-lib.sh reads a heading: a
# line inside a ``` or ~~~ fenced block, or indented four spaces or a tab as an
# indented example, is never a marked line, so a fenced `Captain:` sample cannot
# pass the provenance gate as the ship contract's intent (issue 3608).
fm_brief_marked_captain_words() {  # <task-body>
  printf '%s\n' "$1" | awk '
    {
      scan = $0
      spaces = 0
      while (spaces < 3 && substr(scan, 1, 1) == " ") {
        scan = substr(scan, 2)
        spaces++
      }
      marker = substr(scan, 1, 1)
      marker_len = 0
      if (marker == "`" || marker == "~") {
        while (substr(scan, marker_len + 1, 1) == marker) marker_len++
      }
      if (marker_len >= 3) {
        if (!fenced) {
          fenced = 1
          fence_marker = marker
          fence_len = marker_len
        } else if (marker == fence_marker && marker_len >= fence_len && substr(scan, marker_len + 1) ~ /^[[:space:]]*$/) {
          fenced = 0
        }
        next
      }
      if (fenced || substr(scan, 1, 1) ~ /^[ \t]$/) next
      if (match(scan, /^(\[captain\]|Captain('\''s (words|ask|intent))?:)[[:space:]]*/)) {
        words = substr(scan, RLENGTH + 1)
        if (words ~ /[^[:space:]]/) print words
      }
    }
  '
}

fm_brief_intent_overlay() {  # <captain-intent>
  cat <<'EOF'

# Current no-mistakes intent contract
This section supersedes every earlier brief instruction about constructing `--intent`, but not later clarifications actually supplied by the captain.
Use everything under `## Captain intent authorized for --intent` through the end of this brief, including any nested subheadings but excluding that heading, plus any later words the captain actually supplied as `--intent`; never include Firstmate specification or other mixed Task content.
Preserve those words without adding speaker labels or direct address.
Firstmate-authored constraints, acceptance criteria, implementation details, decisions, and tradeoffs are specification, not captain intent.
The Definition of done's rule that `--intent` must be self-sufficient still governs the string you pass: resolve any report, decision, or PR the intent below refers to into its substance rather than passing the pointer.

## Captain intent authorized for --intent
EOF
  printf '%s\n' "$1"
}

# Accept the current contract when both bodies have content, or an explicitly
# operational assignment supplies its provenance and only a Firstmate spec.
# Briefs predating that contract remain valid when their # Task body has content.
fm_brief_task_content_valid() {  # <file>
  local file=$1 intent spec task provenance has_intent=0 has_spec=0
  [ -f "$file" ] && [ -r "$file" ] || return 1
  fm_brief_task_heading_present "$file" "## Captain's intent" && has_intent=1
  fm_brief_task_heading_present "$file" "## Firstmate spec" && has_spec=1
  if [ "$has_intent" -eq 1 ] || [ "$has_spec" -eq 1 ]; then
    [ "$has_spec" -eq 1 ] || return 1
    spec=$(fm_brief_task_heading_body "$file" "## Firstmate spec")
    [ -n "$(printf '%s' "$spec" | tr -d '[:space:]')" ] || return 1
    if [ "$has_intent" -eq 1 ]; then
      intent=$(fm_brief_task_heading_body "$file" "## Captain's intent")
      [ -n "$(printf '%s' "$intent" | tr -d '[:space:]')" ] || return 1
    else
      fm_brief_task_heading_present "$file" "## Captain's requirements" && return 1
      provenance=$(fm_brief_task_heading_body "$file" "## Assignment provenance")
      [ -n "$(printf '%s' "$provenance" | tr -d '[:space:]')" ] || return 1
    fi
    return 0
  fi
  task=$(fm_brief_heading_body "$file" "# Task")
  [ -n "$(printf '%s' "$task" | tr -d '[:space:]')" ]
}

# Existing briefs remain readable without a source receipt. A declaration
# with IDs is a claim checked independently of the editable intent and list.
fm_brief_source_validate() {  # <file>
  local file=$1 sources intent
  fm_brief_task_heading_present "$file" "## Captain's sources" || return 0
  sources=$(fm_brief_task_heading_body "$file" "## Captain's sources")
  [ "$sources" != unknown ] || return 0
  intent=$(fm_brief_task_heading_body "$file" "## Captain's intent")
  printf '%s' "$intent" | python3 -I "${BASH_SOURCE[0]%/*}/fm-task-authority.py" validate-intent "$file" "$sources"
}

# Print the first `## Captain's intent` body line that opens with an operator
# address spelling; fail when there is none. The body is never rewritten.
fm_brief_intent_address_line() {  # <file>
  fm_brief_task_heading_body "$1" "## Captain's intent" | awk '
    /^[[:space:]]*(Captain('\''s (words|ask|intent))?:|Captain,)/ { print; found = 1; exit }
    END { exit !found }
  '
}

# `## Requested steps` lists the work steps the brief asks for beyond the
# numbered requirements; each line cites the captain's words in «...» and the
# cited words must appear verbatim inside a «...» span of `## Captain's intent`,
# so a step the captain never asked for cannot be written as if he had. The
# scaffold's default line (`- none ...`) asks for no step. Print each line whose
# citation is missing or not found; a brief without the section (written before
# this contract) prints nothing, and fm-spawn.sh warns once and continues.
fm_brief_steps_untraced() {  # <file>
  local file=$1 steps intent
  fm_brief_task_heading_present "$file" "## Requested steps" || return 0
  steps=$(fm_brief_task_heading_body "$file" "## Requested steps")
  intent=$(fm_brief_task_heading_body "$file" "## Captain's intent")
  PYTHONUTF8=1 python3 -I -c '
import re, sys
intent, steps = sys.argv[1], sys.argv[2]
norm = lambda t: " ".join(t.split()).casefold()
spans = [norm(m) for m in re.findall(r"\u00ab([^\u00bb]*)\u00bb", intent)]
for line in steps.splitlines():
    text = line.strip()
    if not text or re.match(r"^[-*]?\s*none\b", text, re.I):
        continue
    cites = [norm(m) for m in re.findall(r"\u00ab([^\u00bb]*)\u00bb", text)]
    if not cites or not all(c and any(c in sp for sp in spans) for c in cites):
        print(line)
' "$intent" "$steps"
}

# The `nm-<run>-<step>` decision key this block mandates is load-bearing beyond
# the brief itself: the watcher binds an open `needs-decision` to the run a
# crew's current state reports by matching exactly that shape
# (wedge_wait_evidence in bin/fm-watch.sh, through
# status_has_open_needs_decision in bin/fm-classify-lib.sh), which is what buys
# a lane parked at a human-owed gate the long recheck cadence instead of a
# wedge escalation. A gate escalated under any other key still reads as a
# suspected wedge.
fm_ask_user_escalation_block() {  # <data-dir> <task-id>
  local data=$1 id=$2
  cat <<EOF
   For a no-mistakes ask-user gate specifically, escalate all ask-user findings as one event plus one snapshot file, using that same shape even when the gate holds only a single ask-user finding: write only the ask-user findings, verbatim and unparaphrased (id, severity, file, line, description, authority), to \`$data/$id/nm-<run>-findings.txt\`, then report the gate with
   \`needs-decision [at=<epoch>] [key=nm-<run>-<step>]: ask-user findings=<id1>,<id2>,... file=$data/$id/nm-<run>-findings.txt\`
   naming every ask-user finding id from that gate. The status line only points at the file; it never restates or summarizes a finding's content.
EOF
}

# The forge-independent middle of the no-mistakes contract: how a worker drives
# the pipeline, what `--intent` may carry, and the two firstmate-specific rules.
# Written once; only the two sentences about a green PR depend on the forge,
# because on gerrit the ci step is skipped and there is no PR to report.
fm_nm_driving_block() {  # <forge>
  local pr_return_line='' pr_reattach_clause=';' drive_block wait_cfg
  if [ "$1" != gerrit ]; then
    pr_return_line="Only a drive call's return reports the green PR: \`no-mistakes axi status\` shows progress but never reports \`checks-passed\` while the ci step is still monitoring the PR for merge, so never wait on a status poll for the next gate or outcome.
"
    pr_reattach_clause="; once checks are green it returns \`checks-passed\` immediately, and"
  fi
  # config/wait-no-turns selects the foreground drive. Absent, the text matches
  # the backgrounded drive a home had before that flag.
  wait_cfg=${CONFIG:-${FM_CONFIG_OVERRIDE:-${FM_HOME:-}/config}}
  if [ -e "$wait_cfg/wait-no-turns" ]; then
    drive_block="Drive the run with ONE foreground \`no-mistakes axi run\` and let it block.
It bounds its own hold for you: \`--wait\` (default 8m) exists precisely so a harness with a ten-minute command cap gets a structured return instead of being killed mid-hold.
Declare that wait using the brief's status-reporting rule before the foreground drive call.
Never background a wait, and never arm a timer to stand in for one: a backgrounded call returns in milliseconds, so it does not wait at all, and every timer left behind fires later as a paid wake for nothing.
${pr_return_line}Whenever a drive call returns without a gate or an outcome - its own wait elapsed, or it was killed or timed out - that is not a failure: reattach at once by re-running \`no-mistakes axi run\` without flags, and issue the same foreground call again, one at a time, until a gate or outcome comes back${pr_reattach_clause} if it refuses because no run is active, read the finished outcome from \`no-mistakes axi status\`."
  else
    drive_block="One drive call blocks until the next gate or outcome, which routinely outlives what your harness lets a single command run: Claude Code kills a command at ten minutes maximum, while one fix round is capped around thirty minutes and up to three rounds chain.
So background the drive call instead of sitting in one blocking hold your harness will kill, and read its return when it finishes.
Declare that wait using the brief's status-reporting rule before waiting on the backgrounded drive call.
Where a harness's own command limit is not established, assume it bounds commands and use that same backgrounded shape.
${pr_return_line}Whenever a drive call returns without a gate or an outcome - its own wait elapsed, or it was killed or timed out - reattach at once by re-running \`no-mistakes axi run\` without flags, backgrounded the same way${pr_reattach_clause} if it refuses because no run is active, read the finished outcome from \`no-mistakes axi status\`."
  fi
  cat <<EOF
You drive no-mistakes by responding to its gates, not by implementing fixes.
Follow the guidance no-mistakes itself provides for the mechanics: it loads when you invoke /no-mistakes, and \`no-mistakes axi run --help\` plus the \`help\` lines in each \`axi\` response are authoritative and version-matched to the installed binary.
When starting no-mistakes, pass \`--intent\` as only this brief's \`## Captain's intent\` subsection body, not its heading, plus any later words the captain actually said.
Preserve the actual words without adding speaker labels or direct address; the subsection heading supplies provenance outside the pipeline input.
For a legacy brief with no such subsection, include only words on lines marked \`[captain] \`, excluding that metadata prefix; never copy its mixed \`# Task\` wholesale.
If it has no provenance-marked captain words, stop and ask firstmate instead of starting no-mistakes.
Do not include \`## Firstmate spec\`, later Firstmate build constraints, or your own decisions and tradeoffs.
The \`--intent\` string you pass must be self-sufficient: that string plus the codebase must let a reader reconstruct roughly the same specification, without depending on a separate report, a PR, or context that lives only in this conversation.
When the captain's intent refers to a report, decision, or PR ("do items 1, 2, 3, and 7 of the report"), write the substance of the referenced items into \`--intent\` in the captain's terms, not only the pointer; that substance is the captain's ask by reference, while Firstmate's build instructions and your own decisions still stay out.
This replaces the no-mistakes skill's advice to enrich \`--intent\` with decisions and tradeoffs; that advice does not apply to Firstmate-dispatched work.
Do not hand-edit, commit, or fix findings yourself while a run is active - the pipeline applies every fix.

$drive_block
A killed or timed-out call is never evidence the daemon died: the daemon accepts your response immediately and runs the round in the background, so the call was only ever waiting for a read while the run kept working.
Reattach and keep going rather than reporting the pipeline blocked; rule 7 owns the checks that decide when a pipeline block is real.

Two firstmate-specific rules layer on top of that guidance:
- ask-user findings are never yours to answer: escalate to firstmate using rule 6's ask-user format and stop.
  Firstmate applies \`ask-user-authority\` and obtains any required captain decision.
  When the decision comes back, feed it to the gate with \`no-mistakes axi respond\` and let the pipeline apply it - do not route the question to "the user" or implement the fix yourself.
- NEVER pass \`--yes\` (or \`-y\`) to \`no-mistakes axi run\` or \`no-mistakes axi respond\`. It is banned fleet-wide.
  It auto-resolves every gate including ask-user findings with no escalation, and answering your own ask-user finding is a hard rule violation.
EOF
}

# How a worker on a forge=gerrit project publishes, shared by both publishing
# modes so the one push, the Change-Id rule, and the ready report are written
# once. gerrit-axi owns the squash mechanics; this names the one call and what
# to read back from it.
fm_gerrit_publish_block() {
  cat <<EOF
Publish from this copy with \`gerrit-axi\`, never with \`git push\`:
1. Run \`git fetch origin\` so the server's branch tip is in this repository; \`gerrit-axi\` reads its base off the server and refuses when that tip is not here.
2. Run \`gerrit-axi publish --squash --json\`, adding \`--branch <b>\` only when the task names a target branch other than the server's default.
   It is one push to \`refs/for/<branch>\` that turns every commit since your branch left the server's branch into ONE change carrying the oldest commit's message, so that message is the review description: make it the one you want reviewed.
   It keeps any \`Change-Id\` a commit already carries and stamps one into the oldest commit when it has none, rewriting your local branch's messages only.
   Never edit, remove, or regenerate a \`Change-Id\`: a different one creates a different change and orphans the first one's review, while the same one adds a patch set to it.
   Never pass \`--stack\`: a stack of changes is not published from this fleet until it can be watched by its membership pinned when its watch is armed, and the watch follows exactly one change.
3. Read the record it prints: \`ok\` must be \`true\`, and the one row of its \`changes\` table is your change. Its \`url\` is the change URL; when \`url\` is null, write \`https://<host>/c/<project>/+/<change>\` from your \`origin\` remote's host and that row's \`project\` and \`change\`.
   A failure prints a typed error record instead; fix what it names and publish again, which updates the same change rather than creating another.
Then append \`done [at=<epoch>]: PR {change url} published for review\` to the status file and stop. You are finished.
That \`done:\` is accepted only when the change's current patch set on the server carries this copy's HEAD tree, so commit nothing after publishing; if you must change the work, commit it and publish again before reporting done.
A \`done:\` whose URL is not the canonical \`https://<host>/c/<project>/+/<number>\` change URL is refused.
There is no pull request, no \`gh-axi\` call, and no forge CI result to report: a human reviewer approves and submits the change on the server, and firstmate relays that outcome.
EOF
}

# What a worker does when a higher-priority rule in its own session - such as a
# captain rule that allows no-mistakes or GitHub Actions only on an explicit
# request - forbids the delivery path its contract names. That rule already
# states the captain's default, so the worker neither asks nor stops: it
# finishes and checks the work locally, then reports the obstacle under the
# fixed `delivery-fallback` key that bin/fm-delivery-fallback.sh answers by
# switching the task to that default and sending the replacement contract.
# Rendered into every contract that publishes through a push, a pull request,
# or the pipeline; local-only publishes nothing, and an external review tool's
# upload is configured by the home rather than gated by such a rule.
fm_dod_path_unavailable_block() {
  cat <<EOF
If a higher-priority rule in your session forbids the delivery path above for this task - such as a captain rule that allows no-mistakes only on an explicit request, or one that allows triggering GitHub Actions, as your push or PR would, only on an explicit request - that rule is the captain's standing answer, not a question.
Where the target repository's GitHub Actions are disabled (check \`gh-axi api repos/<owner>/<repo>/actions/permissions\` for \`enabled=false\`), a push or PR triggers nothing: that is not a use of Actions, so publishing there never needs Actions authorization.
Never append \`needs-decision\` about how to deliver, and do not stop: finish the implementation, run the project's affected local checks, and commit.
Then append \`blocked [key=delivery-fallback] [at=<epoch>]: {path} forbidden by {the rule, quoted briefly}; its stated default: {the path that rule names, or none}\` and wait for the replacement Definition of done that firstmate sends to your steering inbox.
EOF
}

fm_dod_block() {  # <mode> <task-id> [branch] [<forge>] [<base>] [<consent>]
  local mode=$1 id=$2 forge=${4:-none} base=${5:-} consent=${6:-}
  local branch=${3:-fm/$id} pr_base='' nm_base='' base_q contract_forge='' contract_consent='' forge_cli=gh-axi draft_check adapter
  fm_forge_valid_for_mode "$forge" "$mode" fm_dod_block || return 1
  fm_base_branch_valid "$base" "$mode" "$forge" fm_dod_block || return 1
  if [ -n "$consent" ]; then
    if [ "$mode" = local-only ]; then
      echo "error: fm_dod_block: upstream consent authorizes a publication that local-only never performs; drop it" >&2
      return 1
    fi
    contract_consent=" upstream-consent=$consent"
  fi
  draft_check="(\`gh-axi pr view <number>\` must print \`draft: no\`, where <number> is the PR number from your PR URL); if it is a draft, mark it ready with \`gh-axi pr ready <number>\`."
  if [ "$forge" = forgejo ]; then
    contract_forge=' forge=forgejo'
    forge_cli=tea
    draft_check="(\`tea api --repo <owner>/<repo> /repos/{owner}/{repo}/pulls/<number>\` must show \`draft\` as false, where <owner>/<repo> and <number> come from your PR URL); Forgejo marks a draft by a work-in-progress title prefix such as \`WIP:\`, so if it is a draft, remove that prefix with \`tea pulls edit <number> --repo <owner>/<repo> --title '<title without the prefix>'\`."
  fi
  if [ -n "$base" ]; then
    printf -v base_q '%q' "$base"
    pr_base=", against the base branch \`$base\` (\`--base $base_q\`), not the repository default"
    nm_base="This task's base branch is \`$base\`, not the repository default: pass \`--base-branch $base_q\` on every \`no-mistakes axi run\` that starts a run, so the pipeline rebases onto, opens its PR against, and watches CI for that branch.
"
  fi
  case "$mode:$forge" in
    direct-PR:gerrit)
      cat <<EOF
# Definition of done
Delivery contract: mode=direct-PR forge=gerrit shape=squash$contract_consent
Ship branch: $branch
This task ships **direct-PR** to a Gerrit review server: you publish the change yourself, without the no-mistakes pipeline.
Gerrit has no pull requests, so there is nothing to open; publishing creates the change.
The task is complete only when committed on your branch.
When it is implemented and committed, publish it.
EOF
      fm_gerrit_publish_block
      cat <<EOF
Do NOT run /no-mistakes.
EOF
      fm_dod_path_unavailable_block
      ;;
    no-mistakes:gerrit)
      cat <<EOF
# Definition of done
Delivery contract: mode=no-mistakes forge=gerrit shape=squash$contract_consent
Ship branch: $branch
This project's review server is Gerrit: it has no pull requests and no forge CI the pipeline can watch, so **no-mistakes runs here as a review pass that ends at a ready branch**, and you then publish that branch as one change.
Pass \`--skip push,pr,ci\` on every \`no-mistakes axi run\` for this task, and skip nothing else: \`review\`, \`test\`, \`document\`, and \`lint\` are the whole point of the run.
Those three are the only steps that reach a forge, and skipping them is a supported outcome, not a degraded one.
The task is complete only when committed on your branch.
When you believe it is complete, append \`done [at=<epoch>]: {summary}\` to the status file and stop.
Firstmate will then instruct you to run /no-mistakes to validate.
That first \`done:\` is the handoff that starts the pipeline; it is not a request to publish.

EOF
      fm_nm_driving_block "$forge"
      cat <<EOF

Because \`push\` is skipped, the pipeline's fixes DO NOT arrive in your checkout: each fix round commits onto a branch inside no-mistakes' own local gate repository, and with no push nothing carries those commits back to you.
Your tree never goes dirty and nothing interrupts you, so a passed run whose fixes are still in the gate looks exactly like a passed run whose fixes you already have.
You may not publish until you have closed that gap:
1. After the run reaches its outcome, read \`branch_sync.next_action\` from \`no-mistakes axi status\`.
2. When its code is \`recover_custody\`, run the exact command that status prints - \`no-mistakes axi sync --recover\` - and confirm \`branch_sync.state\` comes back \`custody_returned\` on a clean tree. The printed command is authoritative if it differs. The \`run_pipeline\` next action status reports after recovery is not an instruction to run again: the recovered head is the one the passed run validated, so publish it.
3. Confirm with \`git log\` that \`$branch\` now carries every fix commit the run made, whether or not step 2 was needed.
An unrecovered fix round is an unfinished task, never housekeeping: publishing without it is how the UNFIXED code reaches review.
Your ready report is refused while the run still holds your branch, while its outcome is missing or not passing, or while your HEAD's tree differs from the run's result.

When the run's outcome is passed, passed-with-skips, or passed-with-override and step 3 holds, publish.
The squashed change carries only the oldest commit's message, so the pipeline's own fix commits never reach the reviewer's description; your report is how they reach the captain.
After publishing and immediately before your ready report, append one line \`note [at=<epoch>]: pipeline changes: {finding} - {fix it made}; {finding} - {fix it made}\` to the status file, one short clause per finding the run fixed, taken from the run's \`fixes\` table and the gate findings its drive calls returned (\`no-mistakes axi logs --step <step> --full\` has the detail); write \`note [at=<epoch>]: pipeline changes: none\` when it fixed nothing.
EOF
      fm_gerrit_publish_block
      fm_dod_path_unavailable_block
      ;;
    direct-PR:external)
      fm_external_review_backup || return 1
      adapter=$(fm_external_review_adapter_body) || return 1
      cat <<EOF
# Definition of done
Delivery contract: mode=direct-PR forge=external$contract_consent
Ship branch: $branch
This task ships **direct-PR** through an external review tool: the tool uploads a snapshot of your local commits itself, so you never push a branch to publish, and there is no pull request to open.
The task is complete only when committed on your branch.
EOF
      if [ -n "$FM_REVIEW_BACKUP_REMOTE" ]; then
        printf '%s\n' "Before uploading, push a durable copy to the backup remote as your first rule names; your done is accepted only when that copy holds your HEAD."
      fi
      cat <<EOF
Follow the review tool instructions below to validate, upload, and bring the review to the stopping point they name.
Write the review title and description in plain English for a reviewer who lacks your context, with no direct address.
Then append \`done [at=<epoch>]: review {url} uploaded for review\` to the status file and stop, with the review's full URL exactly as the tool printed it.
EOF
      if [ -n "$FM_REVIEW_BACKUP_REMOTE" ]; then
        printf '%s\n' "Commit nothing after uploading; if you must change the work, commit it, refresh the backup copy, and upload again before reporting done."
      else
        printf '%s\n' "Commit nothing after uploading; if you must change the work, commit it and upload again before reporting done."
      fi
      cat <<EOF
Do NOT run /no-mistakes. A human approves and merges the review; firstmate relays the outcome.

## Review tool instructions (home configuration)
EOF
      printf '%s\n' "$adapter"
      ;;
    direct-PR:*)
      cat <<EOF
# Definition of done
Delivery contract: mode=direct-PR$contract_forge$contract_consent
Ship branch: $branch
This task ships **direct-PR**: you raise the PR yourself, without the no-mistakes pipeline.
The task is complete only when committed on your branch.
When it is implemented and committed, push your branch and open a PR with \`$forge_cli\` that is ready for review, not a draft$pr_base.
Before you report done, read the PR back from the forge and confirm it is not a draft $draft_check
A draft cannot be merged, so a done report on one leaves the merge unasked.
Then append \`done [at=<epoch>]: PR {url}\` to the status file and stop.
That \`done:\` is accepted only when this copy's HEAD - your latest commit - is pushed to your PR branch; the check tests that commit, not merely that a branch moved.
If you deliberately keep the PR a draft, append \`paused [at=<epoch>]: {why the draft is held}\` instead of done.
Do NOT run /no-mistakes. The configured merge authority decides whether to merge the PR; firstmate relays the outcome.
EOF
      fm_dod_path_unavailable_block
      ;;
    local-only:*)
      cat <<EOF
# Definition of done
Delivery contract: mode=local-only
Ship branch: $branch
This task ships **local-only**: no remote, no PR, no pipeline.
The task is complete only when committed on your branch \`$branch\`. Do NOT push, do NOT open a PR, do NOT merge.
A \`done:\` is accepted when the named head is on this project's shared local branch, not only on a detached copy; the check tests that head, not merely that a branch moved.
Keep a clean fast-forward from the default branch. Rebase if it advances.
When it is implemented and committed, append \`done [at=<epoch>]: ready in branch $branch\` to the status file and stop.
The configured merge authority approves the ready branch, then firstmate merges it into local \`main\` through the guarded fast-forward path.
EOF
      ;;
    no-mistakes:*)
      cat <<EOF
# Definition of done
Delivery contract: mode=no-mistakes$contract_forge$contract_consent
Ship branch: $branch
The task is complete only when committed on your branch.
When you believe it is complete, append \`done [at=<epoch>]: {summary}\` to the status file and stop.
Firstmate will then instruct you to run /no-mistakes to validate and ship a PR.
That first \`done:\` is the handoff that starts the pipeline, which owns the push; it is not a request to push from this copy.
${nm_base}
EOF
      fm_nm_driving_block "$forge"
      cat <<EOF

After /no-mistakes reports CI green (the CI-ready return point - do not wait for it to keep monitoring in the background until merge), read the PR back from the forge and confirm it is not a draft $draft_check
A draft cannot be merged, so a done report on one leaves the merge unasked.
Then append \`done [at=<epoch>]: PR {url} checks green\` and stop. You are finished.
That CI-ready \`done:\` is accepted only when this copy's HEAD - your latest commit - is one the /no-mistakes run pushed, so commit nothing after the run; the check tests that commit, not merely that a branch moved.
If you deliberately keep the PR a draft, append \`paused [at=<epoch>]: {why the draft is held}\` instead of done.
EOF
      fm_dod_path_unavailable_block
      ;;
    *)
      echo "error: fm_dod_block: unknown delivery mode '$mode'" >&2
      return 1 ;;
  esac
  printf "\n%s\n" "For interface changes, read Firstmate's \`.agents/skills/ship-landing/SKILL.md\` before handoff."
}

# 0 when <sha> is contained in a ref under <namespace> in <repo>.
# --contains tests that exact commit, so a branch that moved to a different
# tip does not count.
fm_dod_ref_contains() {  # <repo> <ref-namespace> <sha>
  local repo=$1 ns=$2 sha=$3 hit
  [ -n "$repo" ] && [ -d "$repo" ] || return 1
  [ -n "$sha" ] || return 1
  hit=$(git -C "$repo" for-each-ref --format='%(refname)' --contains="$sha" --count=1 "$ns" 2>/dev/null) || return 1
  [ -n "$hit" ]
}

# 0 when a done: note reports the no-mistakes CI-ready PR (`PR <url> checks
# green`, with any surrounding text). bin/fm-crew-state.sh takes its CI-ready
# path on this same test, so every CI-ready line it acts on is gated.
fm_dod_note_reports_ci_ready() {  # <note>
  case "$1" in
    *"checks green"*) ;;
    *) return 1 ;;
  esac
  fm_dod_note_has_pr_reference "$1"
}

# 0 when a note contains a PR/MR URL or a PR #<n> / PR#<n> token,
# not the bare letters PR inside words such as PROD or PROPERTIES.
fm_dod_note_has_pr_reference() {  # <note>
  printf '%s' "$1" \
    | grep -Eq '(^|[^[:alnum:]])PR[[:space:]]*#[0-9]+([^[:alnum:]]|$)|/pull/[0-9]+([^[:alnum:]]|$)|/pulls/[0-9]+([^[:alnum:]]|$)|/merge_requests/[0-9]+([^[:alnum:]]|$)'
}

# 0 when a done: note reports a change published to a Gerrit review server
# (`PR <change url> published for review`), which is the ready report of both
# publishing modes on that forge.
fm_dod_note_reports_published_change() {  # <note>
  case "$1" in
    *PR*"published for review"*) return 0 ;;
  esac
  return 1
}

# 0 when a done: note reports a review uploaded through an external review tool
# (`review <url> uploaded for review`), the ready report on forge=external.
fm_dod_note_reports_uploaded_review() {  # <note>
  case "$1" in
    review\ https://*\ uploaded\ for\ review*) return 0 ;;
  esac
  return 1
}

# The review URL from a `done: review <url> uploaded for review` note, or empty.
fm_dod_review_url_from_done_note() {  # <note>
  local url
  fm_dod_note_reports_uploaded_review "$1" || return 1
  url=${1#review }
  url=${url%% *}
  printf '%s\n' "$url"
}

# The forge=external half of the gate. The snapshot lives in a tool firstmate
# cannot read, so a URL that passes fm_external_review_url_parse is the whole
# claim unless spawn recorded a personal backup remote (backup_remote= and
# backup_prefix= in <meta>); then HEAD must also be on that remote's backup
# namespace. A PR report is refused, because no pull request exists here.
fm_dod_accept_external_review_done() {  # <worktree> <project> <line> <meta>
  local wt=$1 project=$2 line=$3 meta=$4 note url remote prefix sha
  note=$(status_line_note "$line")
  if ! url=$(fm_dod_review_url_from_done_note "$note"); then
    printf '%s\n' "this project ships through an external review tool, so the ready report is \`review <url> uploaded for review\`, never a PR"
    return 1
  fi
  if ! fm_external_review_url_parse "$url"; then
    printf '%s\n' "the review URL $url is not a canonical https review URL (no query, fragment, or forge pull request), or does not match config/external-review-url"
    return 1
  fi
  remote=$(fm_dod_meta_value "$meta" backup_remote)
  [ -n "$remote" ] || return 0
  prefix=$(fm_dod_meta_value "$meta" backup_prefix)
  if [ -z "$prefix" ]; then
    printf '%s\n' "the task records backup remote $remote with no backup prefix, so the durable copy cannot be verified"
    return 1
  fi
  if [ -z "$wt" ] || [ ! -d "$wt" ] || ! sha=$(git -C "$wt" rev-parse --verify HEAD 2>/dev/null); then
    printf '%s\n' "named head cannot be verified: worktree missing or not a git copy"
    return 1
  fi
  fm_dod_ref_contains "$wt" "refs/remotes/$remote/$prefix*" "$sha" && return 0
  fm_dod_ref_contains "$project" "refs/remotes/$remote/$prefix*" "$sha" && return 0
  printf '%s\n' "named head $sha is not on the backup remote $remote under $prefix; push the durable copy and fetch it before reporting done"
  return 1
}

# 0 when this ship done: is one the named-head gate must accept or refuse.
# no-mistakes pre-validation done: is the pipeline handoff and is not gated.
# Empty mode is treated as no-mistakes, the unregistered-project default.
fm_dod_should_gate_ship_done() {  # <kind> <mode> <line>
  local note
  [ "$1" = ship ] || return 1
  [ "$(status_line_verb "$3")" = "done" ] || return 1
  note=$(status_line_note "$3")
  case "$2" in
    direct-PR|local-only) return 0 ;;
    no-mistakes|'')
      fm_dod_note_reports_ci_ready "$note" || fm_dod_note_reports_published_change "$note" ;;
    *) return 1 ;;
  esac
}

# The PR/MR URL from a `done: PR <url>...` note, or empty.
fm_dod_pr_url_from_done_note() {  # <note>
  local note=$1 url
  case "$note" in
    PR\ https://*|PR\ http://*) ;;
    *) return 1 ;;
  esac
  url=${note#PR }
  url=${url%% *}
  printf '%s\n' "$url"
}

# The last recorded <key>= value in <meta>, or empty.
fm_dod_meta_value() {  # <meta> <key>
  grep "^$2=" "$1" 2>/dev/null | tail -1 | cut -d= -f2-
}

# 0 when the forge's head for a PR is the head the done names. In no-mistakes
# mode the pipeline pushes it, possibly with commits the worker clone never
# fetched. A direct-PR worker pushes from its own copy, so its named head stays
# that copy's HEAD and a later unpushed commit is refused.
fm_dod_forge_head_is_named_head() {  # <mode>
  case "$1" in
    no-mistakes|'') return 0 ;;
  esac
  return 1
}

# 0 when <url> is the task's recorded pr= and the forge holds its head:
# bin/fm-pr-check.sh recorded the forge's pr_head= for it in no-mistakes mode,
# or the merge poll recorded it merged (<state>/<id>.pr-poll-merge-notified,
# bin/fm-pr-lib.sh). That head is stored outside the worker copy even when
# this clone never fetched it or fleet sync pruned its branch after a squash
# merge. A recorded Gerrit change needs neither: its pr= is written only after
# the live published-tree check accepted it.
fm_dod_recorded_pr_on_forge() {  # <state> <id> <meta> <mode> <url>
  local state=$1 id=$2 meta=$3 mode=$4 url=$5
  [ -n "$meta" ] && [ -f "$meta" ] || return 1
  [ "$(fm_dod_meta_value "$meta" pr)" = "$url" ] || return 1
  if fm_dod_forge_head_is_named_head "$mode" && [ -n "$(fm_dod_meta_value "$meta" pr_head)" ]; then
    return 0
  fi
  ( fm_pr_url_parse "$url" \
    && { [ "$FM_PR_PROVIDER" = gerrit ] \
      || fm_pr_poll_merge_already_notified "$state" "$id" \
        "$FM_PR_PROVIDER" "$FM_PR_HOST" "$FM_PR_PATH" "$FM_PR_NUMBER"; } )
}

# 0 when <url> names a Gerrit change whose current patch set carries the tree of
# the worktree's HEAD. The revision is read live and bounded, because the server
# is the only place a refs/for/ push leaves it, and it must already be an object
# in the worktree - the publish that made it ran there - so a patch set pushed
# from elsewhere matches only once this copy holds it.
fm_dod_gerrit_change_carries_head() {  # <worktree> <url>
  local wt=$1 url=$2 revision head_tree revision_tree lib
  fm_pr_url_parse "$url" || return 1
  [ "$FM_PR_PROVIDER" = gerrit ] || return 1
  lib="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-pr-lib.sh"
  # shellcheck disable=SC2016  # The inner script expands after bash -c receives positional args.
  revision=$(fm_run_timed 10 bash -c '
    . "$1"
    fm_pr_gerrit_read_revision "$2" "$3" || exit 1
    printf "%s\n" "$FM_PR_RECORD_REVISION"
  ' _ "$lib" "$FM_PR_HOST" "$FM_PR_NUMBER" 2>/dev/null) || return 1
  fm_pr_head_valid "$revision" || return 1
  head_tree=$(git -C "$wt" rev-parse --verify --quiet 'HEAD^{tree}' 2>/dev/null) || return 1
  revision_tree=$(git -C "$wt" rev-parse --verify --quiet "$revision^{tree}" 2>/dev/null) || return 1
  [ -n "$head_tree" ] && [ "$head_tree" = "$revision_tree" ]
}

# 0 when the worker copy holds the result of its own passed no-mistakes run:
# the run's outcome is passed, passed-with-skips or passed-with-override (the
# passing set bin/fm-crew-state.sh reads), that pipeline owns no unreturned work (branch_sync.next_action.code is neither
# recover_custody nor continue_active_run) and HEAD's tree equals the tree of the
# pipeline's current head resolved in this copy. On a Gerrit project push is
# skipped, so a fix round's commits stay in the gate until custody is recovered,
# and a copy that publishes before recovering has a server patch set that agrees
# with its own unfixed HEAD - the published-tree check alone accepts it. Trees
# are compared rather than ancestry because the publish stamps a Change-Id and
# rewrites the branch's messages. An unreadable status refuses, as an unreadable
# change does. 1 when refused; stdout then holds a one-line reason.
fm_dod_nm_custody_returned() {  # <worktree>
  local wt=$1 out outcome code pipeline_head head_tree pipeline_tree
  if ! out=$(fm_nm_run_checked "$wt" 15 axi status) || ! printf '%s\n' "$out" | grep -q '^run:'; then
    printf '%s\n' "the no-mistakes run for this copy could not be read, so its fixes cannot be proven recovered"
    return 1
  fi
  outcome=$(fm_nm_strip_quotes "$(fm_nm_field "$out" outcome)")
  case "$outcome" in
    passed|passed-with-skips|passed-with-override) ;;
    *)
      printf '%s\n' "the no-mistakes run for this copy has outcome ${outcome:-(none)}, not a pass, so the published work is not validated"
      return 1 ;;
  esac
  code=$(fm_nm_branch_sync_nested "$out" next_action code)
  case "$code" in
    recover_custody|continue_active_run)
      printf '%s\n' "the no-mistakes run still holds this copy's branch (next action $code), so its fixes are not recovered into the published work"
      return 1 ;;
  esac
  pipeline_head=$(fm_nm_branch_sync_nested "$out" pipeline current_head)
  [ -n "$pipeline_head" ] || pipeline_head=$(fm_nm_strip_quotes "$(fm_nm_field "$out" head_sha)")
  head_tree=$(git -C "$wt" rev-parse --verify --quiet 'HEAD^{tree}' 2>/dev/null) || head_tree=
  pipeline_tree=
  if fm_pr_head_valid "$pipeline_head"; then
    pipeline_tree=$(git -C "$wt" rev-parse --verify --quiet "$pipeline_head^{tree}" 2>/dev/null) || pipeline_tree=
  fi
  if [ -z "$head_tree" ] || [ -z "$pipeline_tree" ] || [ "$head_tree" != "$pipeline_tree" ]; then
    printf '%s\n' "this copy's HEAD does not carry the no-mistakes run's result ${pipeline_head:-(unknown head)}, so the pipeline's fixes are not in the published work"
    return 1
  fi
  return 0
}

# 0 when <sha> is reachable from a ref that survives the disposable worktree:
# any remote-tracking ref, or - for local-only - heads in the project clone.
fm_dod_named_head_reachable_outside_worktree() {  # <worktree> <project> <mode> <sha>
  local wt=$1 project=$2 mode=$3 sha=$4
  fm_dod_ref_contains "$wt" refs/remotes "$sha" && return 0
  fm_dod_ref_contains "$project" refs/remotes "$sha" && return 0
  [ "$mode" = local-only ] && fm_dod_ref_contains "$project" refs/heads "$sha"
}

# 0 when <line> is not a ship done: to gate, when the task's meta records
# forge=external and fm_dod_accept_external_review_done accepts it, when it
# names the task's recorded PR whose head the forge holds, when it names a
# Gerrit change whose current patch set carries the worker copy's HEAD tree, or otherwise when its named
# head - the worker copy's HEAD - is reachable outside that disposable copy. A
# published-for-review report that names no Gerrit change is refused.
# There is no free-text SHA scan: a SHA that happens to appear in the note is
# not the named head. 1 when
# the claim is refused; stdout then holds a one-line reason and no other
# output. <state> <id> <meta> supply pr=,
# pr_head=, and the merge-notified marker; <meta> may be a captured copy
# (bin/fm-fleet-snapshot.sh), so the marker is read from <state>.
fm_dod_accept_ship_done() {  # <kind> <mode> <worktree> <project> <line> [<state> <id> <meta>]
  local kind=$1 mode=$2 wt=$3 project=$4 line=$5 state=${6:-} id=${7:-} meta=${8:-} url sha gerrit
  if [ "$(status_line_verb "$line")" = "done" ] && [ -n "$state" ] && [ -n "$id" ]; then
    fm_dod_accept_requirements "${FM_DATA_OVERRIDE:-${DATA:-${FM_HOME:-${state%/*}}/data}}/$id/brief.md" "${FM_DATA_OVERRIDE:-${DATA:-${FM_HOME:-${state%/*}}/data}}/$id/acceptance.json" "$kind" || return 1
  fi
  fm_dod_should_gate_ship_done "$kind" "$mode" "$line" || return 0
  if [ -n "$meta" ] && [ "$(fm_dod_meta_value "$meta" forge)" = external ]; then
    fm_dod_accept_external_review_done "$wt" "$project" "$line" "$meta"
    return
  fi
  if url=$(fm_dod_pr_url_from_done_note "$(status_line_note "$line")") \
    && fm_dod_recorded_pr_on_forge "$state" "$id" "$meta" "$mode" "$url"; then
    return 0
  fi
  if [ -z "$wt" ] || [ ! -d "$wt" ]; then
    printf '%s\n' "named head cannot be verified: worktree missing"
    return 1
  fi
  if ! git -C "$wt" rev-parse --git-dir >/dev/null 2>&1; then
    printf '%s\n' "named head cannot be verified: worktree is not a git copy"
    return 1
  fi
  sha=$(git -C "$wt" rev-parse --verify HEAD 2>/dev/null) || {
    printf '%s\n' "named head could not be resolved"
    return 1
  }
  if [ "$mode" = local-only ] && [ -n "$state" ] && [ -n "$id" ]; then
    local bin="${BASH_SOURCE[0]%/*}"
    fm_local_review_landing_check "$bin" "$state" "$id" "$sha" 2>&1 || return 1
  fi
  gerrit=0
  [ -n "$url" ] && fm_pr_url_parse "$url" && [ "$FM_PR_PROVIDER" = gerrit ] && gerrit=1
  if [ "$gerrit" = 0 ] && fm_dod_note_reports_published_change "$(status_line_note "$line")"; then
    printf '%s\n' "the published-for-review report does not name a Gerrit change in the canonical https://<host>/c/<project>/+/<number> form"
    return 1
  fi
  if [ "$gerrit" = 1 ]; then
    case "$mode" in
      no-mistakes|'')
        fm_dod_nm_custody_returned "$wt" || return 1 ;;
    esac
    if fm_dod_gerrit_change_carries_head "$wt" "$url"; then
      return 0
    fi
    printf '%s\n' "named head $sha is not the published content of $url: the change's current patch set does not carry this copy's HEAD tree, or it could not be read"
    return 1
  fi
  if fm_dod_named_head_reachable_outside_worktree "$wt" "$project" "$mode" "$sha"; then
    return 0
  fi
  printf '%s\n' "named head $sha is unreachable outside the worker copy"
  return 1
}
