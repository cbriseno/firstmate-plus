#!/usr/bin/env python3
"""Task-local source and scope receipts used by fm-brief, fm-promote and fm-send.

The Firstmate handling the source attests to its author and reference. The
reference is for checking against the original message, decision or grant.
The tool checks exact text and task binding, never interprets free-form scope.
Receipts are immutable and content-addressed. Historical or unknown sources
remain readable but cannot authorize a new guarantee or a change of phase.
"""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import stat
import subprocess
import sys
import tempfile


CODE = Path(__file__).resolve().parent
HOME = Path(os.environ.get("FM_HOME") or os.environ.get("FM_ROOT_OVERRIDE") or CODE.parent)
DATA = Path(os.environ.get("FM_DATA_OVERRIDE") or HOME / "data")
STATE = Path(os.environ.get("FM_STATE_OVERRIDE") or HOME / "state")
TASK_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]*")
RECEIPT_ID = re.compile(r"[0-9a-f]{64}")
EFFECTS = {"promotion": "promote-to-ship", "scope-change": "expand-task-scope"}


def digest(data):
    return hashlib.sha256(data).hexdigest()


def encode(record):
    return (json.dumps(record, ensure_ascii=False, sort_keys=True) + "\n").encode("utf-8")


def text_input():
    text = sys.stdin.buffer.read().decode("utf-8")
    if not text.strip() or "\0" in text:
        raise ValueError("input must be nonempty UTF-8 text without NUL bytes")
    return text


def append_task_record(task, kind):
    """Append a working note under a fixed, open task directory.

    Neither a caller-supplied path nor the contents of an existing record
    can choose a destination. Never replace the contract or a receipt.
    """
    name = {"note": "notes.md", "requirements": "requirements.md"}.get(kind)
    if not name or DATA.absolute() != (HOME / "data").absolute():
        raise ValueError("use fm-brief.sh --task-record TASK note|requirements in the owning home")
    if os.environ.get("FM_TASK_ID") not in (None, "", task):
        raise ValueError("cannot write a different worker's record")
    body = text_input().encode()
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    data_fd = os.open(DATA, flags)
    try:
        directory = os.open(task, flags, dir_fd=data_fd)
        try:
            write_task_record(data_fd, directory, task, name, body)
        finally:
            os.close(directory)
    finally:
        os.close(data_fd)
    print(f"appended data/{task}/{name}")


def write_task_record(data_fd, directory, task, name, body):
    def inspect(filename):
        info = os.stat(filename, dir_fd=directory, follow_symlinks=False)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_nlink != 1:
            raise ValueError("task records require owned regular files with no other links")
        return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns

    def existing():
        try:
            return inspect(name)
        except FileNotFoundError:
            return None

    if os.fstat(directory).st_uid != os.geteuid():
        raise ValueError("the task directory belongs to another user")
    fcntl.flock(directory, fcntl.LOCK_EX | fcntl.LOCK_NB)
    brief = inspect("brief.md")
    before = existing()
    temp = ".record-" + secrets.token_hex(12)
    fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=directory)
    try:
        with os.fdopen(fd, "wb") as output:
            if before:
                source = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
                with os.fdopen(source, "rb") as prior:
                    info = os.fstat(source)
                    if (info.st_dev, info.st_ino) != before[:2]:
                        raise ValueError("the task record changed before reading")
                    last = b""
                    for block in iter(lambda: prior.read(65536), b""):
                        output.write(block)
                        last = block[-1:]
                    if last and last != b"\n":
                        output.write(b"\n")
            output.write(body if body.endswith(b"\n") else body + b"\n")
            output.flush()
            os.fsync(fd)
        if (not os.path.samestat(os.fstat(directory), os.stat(task, dir_fd=data_fd, follow_symlinks=False))
                or inspect("brief.md") != brief or existing() != before):
            raise ValueError("the task changed during the update, inspect the current record before retrying")
        os.replace(temp, name, src_dir_fd=directory, dst_dir_fd=directory)
    finally:
        try:
            os.unlink(temp, dir_fd=directory)
        except FileNotFoundError:
            pass


def receipt_dir(folder):
    directory = folder / "authority"
    if folder.is_symlink() or directory.is_symlink() or not folder.is_dir():
        raise ValueError("authority records must belong to this task")
    return directory


def read_receipt(folder, key, kind):
    if not RECEIPT_ID.fullmatch(key):
        raise ValueError("invalid authority receipt ID")
    path = receipt_dir(folder) / (key + ".json")
    if not path.is_file() or path.is_symlink():
        raise ValueError(f"{kind} receipt {key} is missing")
    contents = path.read_bytes()
    if digest(contents) != key:
        raise ValueError(f"{kind} receipt {key} differs from its ID")
    record = json.loads(contents)
    if record.get("version") != 1 or record.get("type") != kind or record.get("task") != folder.name:
        raise ValueError(f"invalid {kind} receipt for this task")
    return record


def write_receipt(folder, kind, **fields):
    directory = receipt_dir(folder)
    directory.mkdir(exist_ok=True)
    contents = encode(dict(version=1, type=kind, task=folder.name, **fields))
    key = digest(contents)
    path = directory / (key + ".json")
    fd, tmp = tempfile.mkstemp(dir=directory)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(contents)
        try:
            os.link(tmp, path)
        except FileExistsError:
            read_receipt(folder, key, kind)
    finally:
        os.unlink(tmp)
    print(key)


def contract(folder, effect):
    brief = folder / "brief.md"
    if brief.is_symlink() or not brief.is_file():
        raise ValueError("the current task brief is required")
    keys = ("kind", "spawn_gen", "project", "worktree")
    if effect == "scope-change":
        keys += ("scope_authority_gen",)
    fields = task_fields(folder.name, keys)
    phase = fields.get("kind")
    if phase not in ("scout", "ship", "host") or (effect == "promotion" and phase != "scout"):
        raise ValueError(f"{effect} does not apply to the recorded task phase")
    # Keep the receipt field compatible with decisions made before the first
    # resume. Only a verified parked resume carries the original generation.
    scope_generation = fields.pop("scope_authority_gen", None)
    if scope_generation:
        fields["spawn_gen"] = scope_generation
    return dict(brief=digest(brief.read_bytes()), state=str(STATE.resolve()), **fields)


def task_fields(task, keys):
    meta = STATE / (task + ".meta")
    if meta.is_symlink() or not meta.is_file():
        raise ValueError("the current task metadata is required")
    fields = {}
    for line in meta.read_text(encoding="utf-8").splitlines():
        key, _, value = line.partition("=")
        if key in keys:
            if key in fields:
                raise ValueError(f"ambiguous task metadata field {key}")
            fields[key] = value
    return fields


def authority_source(folder, source, effect, current):
    # These are existing explicit grants, scoped to this task or its project.
    # Recheck at use so a grant revoked since the receipt was made cannot apply.
    if source in ("grant:task", "grant:project"):
        scope = folder.name if source == "grant:task" else Path(current.get("project", "")).name
        if not scope:
            raise ValueError("the task has no recorded project for this standing grant")
        grant = subprocess.run(
            [sys.executable, str(CODE / "fm-standing-grants.py"), "match",
             str(DATA / "standing-grants.json"), EFFECTS[effect], scope],
            capture_output=True, check=False,
        )
        if grant.returncode:
            raise ValueError(f"no current {EFFECTS[effect]} standing grant covers {scope}")
        return json.loads(grant.stdout)
    record = read_receipt(folder, source, "source")
    if record.get("author") != "captain" or record.get("retrospective") is not False:
        raise ValueError("a current captain source or an applicable standing grant is required")
    return source


def validate_intent(folder, references, intent):
    keys = [line for line in references.split("\n") if line.strip()]
    if not keys:
        raise ValueError("a Captain's sources section needs a source receipt or 'unknown'")
    if len(keys) != len(set(keys)):
        raise ValueError("duplicate captain source receipt")
    sources = [read_receipt(folder, key, "source") for key in keys]

    def lines(text):
        return [line.removesuffix("\r") for line in text.split("\n") if line.strip()]

    words = {line for source in sources if source["author"] == "captain" for line in lines(source["text"])}
    for number, line in enumerate(lines(intent), 1):
        if line not in words and line.removeprefix("«").removesuffix("»") not in words:
            raise ValueError(f"intent line {number} is absent from the recorded captain sources")


def check_decision(folder, effect, key, current):
    record = read_receipt(folder, key, "decision")
    if record.get("effect") != effect or record.get("contract") != current:
        raise ValueError(f"authority receipt does not cover {effect} under the current brief and task phase")
    if authority_source(folder, record["source"], effect, current) != record.get("source_identity"):
        raise ValueError("authority source changed since the decision was recorded")
    return record["scope"]


def scope_difference(expected, actual):
    """Locate the first difference between two texts without echoing either."""
    if expected.rstrip("\r\n") == actual.rstrip("\r\n"):
        return "only the trailing line breaks differ"
    if expected.replace("\r\n", "\n") == actual.replace("\r\n", "\n"):
        return "only the line-break style differs"
    want, got = expected.split("\n"), actual.split("\n")
    for number, (line, sent) in enumerate(zip(want, got), 1):
        if line != sent:
            if line.strip() == sent.strip():
                return f"line {number} differs only in surrounding spaces"
            return f"the first difference is on line {number}"
    return f"the decision has {len(want)} lines and the steer has {len(got)}"


def check_scope_steer(folder, key, current):
    """Refuse a sender's scope steer with one correction for its first failure.

    The correction names only this task and decision, never recorded text.
    """
    try:
        scope = check_decision(folder, "scope-change", key, current)
    except ValueError as error:
        raise ValueError(
            f"{error}. Next: with the exact paragraph in the current brief, record it, for example "
            f"printf %s '<exact brief paragraph>' | fm-brief.sh --authorize {folder.name} scope-change "
            "<source-id|grant:task|grant:project>, and send the printed decision ID; nothing was sent"
        ) from None
    text = text_input()
    if text != scope:
        raise ValueError(
            f"steer differs from the exact scope authorized in the decision ({scope_difference(scope, text)}). "
            "Next: send the same bytes given to fm-brief.sh --authorize, for example "
            f"FM_SEND_INBOX_STDIN=1 fm-send.sh {folder.name} --scope-change --authority {key} "
            "< authorized-scope.txt; nothing was sent"
        )


def check_amendment(folder, scope, brief_hash):
    brief = (folder / "brief.md").read_bytes()
    if digest(brief) != brief_hash:
        raise ValueError("the brief changed while recording the scope decision")
    result = subprocess.run(
        ["bash", "-ec", r'''
. "$1/fm-brief-heading-lib.sh"
task=$(fm_brief_heading_body - "# Task")
fm_brief_heading_parse - "## Captain's intent" body <<<"$task"
printf '\0'
fm_brief_heading_parse - "## Firstmate spec" body <<<"$task"
printf '\0'
if fm_brief_heading_parse - "## Captain's sources" present <<<"$task"; then
    fm_brief_heading_parse - "## Captain's sources" body <<<"$task"
else
    printf 'unknown'
fi
''', "_", str(CODE)], capture_output=True, check=True, input=brief,
    )
    intent, spec, references = result.stdout.decode("utf-8").split("\0")
    if references.rstrip("\n") != "unknown":
        validate_intent(folder, references, intent)
    paragraph = "\n" + scope.rstrip("\n") + "\n"
    if not any(paragraph in "\n" + section for section in (intent, spec)):
        raise ValueError(
            "record the exact scope change in the durable brief before sending it. "
            "Use one complete paragraph under # Task in ## Firstmate spec or ## Captain's intent. "
            "Include list markers, spacing and line breaks. "
            f"Retry with printf %s '<exact paragraph>' | bin/fm-brief.sh --authorize {folder.name} "
            "scope-change <source-id>. Send that same text with the resulting decision ID."
        )


def verify_steer(folder, filename, effect):
    if not re.fullmatch(r"[0-9]+\.msg", filename):
        raise ValueError("expected a numbered inbox record")
    inbox = STATE / (folder.name + ".inbox")
    path = inbox / filename
    if inbox.is_symlink() or path.is_symlink() or not path.is_file():
        raise ValueError("the steer must belong to the current task inbox")
    header, sep, message = path.read_bytes().decode("utf-8").partition("\n--\n")
    if not sep:
        raise ValueError("invalid steering record")
    items = [line.split("=", 1) for line in header.split("\n")]
    fields = dict(items)
    if (len(items) != len(fields) or fields.get("schema") != "fm-task-inbox.v1"
            or fields.get("sender") != "firstmate"):
        raise ValueError("steer has no recorded Firstmate authority")
    scope = fields.get("scope-authority")
    promotion = fields.get("promotion-authority")
    if effect == "scope-change" and scope and not promotion:
        current = contract(folder, effect)
        if fields.get("task-kind") != current["kind"] or message != check_decision(folder, effect, scope, current):
            raise ValueError("steer differs from the authorized scope or phase")
    elif effect == "promotion" and promotion and not scope:
        meta = task_fields(folder.name, ("kind", "promotion_authority", "promotion_instructions_hash"))
        path = folder / "ship-instructions.md"
        if (fields.get("task-kind") != "ship" or meta.get("kind") != "ship"
                or meta.get("promotion_authority") != promotion or path.is_symlink() or not path.is_file()):
            raise ValueError("steer does not carry the current promotion")
        receipt = read_receipt(folder, promotion, "decision")
        instructions = path.read_bytes()
        if (receipt.get("effect") != "promotion" or digest(instructions) != meta.get("promotion_instructions_hash")
                or instructions.decode("utf-8").rstrip("\n") != message):
            raise ValueError("steer differs from the ship instructions")
    else:
        if not scope and not promotion:
            route = "it arrived as ordinary steering without a typed decision"
        elif scope and promotion:
            route = "it carries more than one typed decision"
        else:
            route = "its typed decision is for another effect"
        raise ValueError(f"steer has no decision for the requested effect: {route}")
    print("verified")


def main():
    command, target, *args = sys.argv[1:]
    if command == "validate-intent":
        references, = args
        validate_intent(Path(target).parent, references, sys.stdin.buffer.read().decode("utf-8"))
        return
    if not TASK_ID.fullmatch(target):
        raise ValueError("invalid task ID")
    folder = DATA / target
    if command == "task-record":
        kind, = args
        append_task_record(target, kind)
        return
    if command == "verify-steer":
        verify_steer(folder, *args)
        return
    if command == "record-source":
        author, reference, *options = args
        if author not in ("captain", "firstmate", "unknown") or options not in ([], ["--retrospective"]):
            raise ValueError("invalid source author")
        if not reference.strip() or not reference.isprintable():
            raise ValueError("source reference must be a nonempty, printable line")
        write_receipt(folder, "source", author=author, retrospective=bool(options),
                      reference=reference, text=text_input())
        return
    if command not in ("authorize", "check") or len(args) != 2 or args[0] not in EFFECTS:
        raise ValueError("invalid task authority command or effect")
    effect, key = args
    current = contract(folder, effect)
    if command == "authorize":
        source_identity = authority_source(folder, key, effect, current)
        scope = text_input()
        if effect == "scope-change":
            check_amendment(folder, scope, current["brief"])
        write_receipt(folder, "decision", effect=effect, source=key,
                      source_identity=source_identity, contract=current, scope=scope)
        return
    if effect == "scope-change":
        check_scope_steer(folder, key, current)
        return
    sys.stdout.write(check_decision(folder, effect, key, current))


if __name__ == "__main__":
    try:
        main()
    except (AttributeError, OSError, TypeError, ValueError, KeyError, subprocess.SubprocessError) as error:
        sys.exit(f"error: {error}")
