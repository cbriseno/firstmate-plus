#!/usr/bin/env python3
"""Correlate the asyncRewake body with a recorded Claude Stop notification.

The caller supplies the session id verified against Claude's process ancestry
and the session and generation recorded by the attempt itself, so a later Stop
can confirm the attempt after the owner ledger has moved to another
generation. The receipt records when the body reached the conversation. This
adapter makes no changes to the wake queue.
"""

import argparse
from datetime import datetime
import hashlib
import json
import os
from pathlib import Path
import stat
import sys
import uuid


STOP_PREFIX = (
    '<task-notification>\n<summary>Stop hook feedback</summary>\n'
    '</task-notification>\n<system-reminder>\n'
    'Stop hook blocking error from command "Stop": '
)
STOP_SUFFIX = '\n\n</system-reminder>'
# Leave room for hook diagnostics and Claude's envelope. Claude 2.1.337
# truncated a 240,000-byte stderr body and retained its ending delimiter.
BATCH_BYTES = 48 * 1024


def transcript(payload, session):
    if payload.get("hook_event_name") != "Stop" or payload.get("session_id") != session:
        raise ValueError("unexpected Claude hook or session")
    path = Path(payload["transcript_path"])
    if not path.is_absolute() or path.name != f"{session}.jsonl":
        raise ValueError("unexpected Claude transcript path")
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    stream = os.fdopen(fd, "rb")
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        stream.close()
        raise ValueError("Claude transcript is not a regular file")
    return stream


def message(attempt, rows):
    lines = [f"Firstmate notices ({attempt['token']})", ""]
    for row in rows:
        heading = f"Notice {row['sequence']}"
        body = row["body"]
        if attempt["part"] is not None:
            start, stop = attempt["part"]
            end = "; final part" if stop == len(body) else "; wait for the next part"
            heading += f" (characters {start + 1}–{stop} of {len(body)}{end})"
            body = body[start:stop]
        lines.extend((heading, body, ""))
    lines.append(f"End of Firstmate notices ({attempt['token']})")
    return "\n".join(lines)


def row_reference(row):
    return [row["sequence"], row["row_sha256"]]


def row_identity(row):
    return [*row_reference(row), hashlib.sha256(row["body"].encode()).hexdigest()]


def previous_part(path, session, cursor):
    try:
        with path.open("rb") as record:
            info = json.loads(record.readline())
            progress = info.get("progress")
            if (progress and info["session"] == session and info["cursor"][:2] == cursor[:2]
                    and 0 <= info["cursor"][2] <= cursor[2]):
                row = json.loads(record.readline())
                if row_identity(row) == progress["row"] and 0 < progress["offset"] < len(row["body"]):
                    return progress, row
    except (AttributeError, IndexError, KeyError, OSError, TypeError, ValueError):
        # A legacy partial receipt stored only the digest. Without its body
        # the next attempt must start from the beginning.
        pass
    return None, None


def choose_rows(attempt, rows, previous_row):
    remaining = BATCH_BYTES - len(message(attempt, []).encode())
    if previous_row is not None:
        # The current snapshot establishes eligibility. The earlier pieces
        # belong to the body fixed at first delivery, including its context.
        reference = row_reference(previous_row)
        if any(row_reference(row) == reference for row in rows):
            return select_part(attempt, previous_row, attempt["progress"]["offset"], remaining)
        attempt["progress"] = None
    chosen = []
    for row in rows:
        size = len(f"Notice {row['sequence']}\n{row['body']}\n\n".encode())
        if size > remaining:
            return chosen or select_part(attempt, row, 0, remaining)
        chosen.append(row)
        remaining -= size
    return chosen


def select_part(attempt, row, start, remaining):
    # The budget is in bytes, but part boundaries are Unicode characters.
    # Reserve space for the part heading as well as the body.
    chunk = row["body"][start:].encode()[:remaining - 256].decode("utf-8", errors="ignore")
    attempt["part"] = [start, start + len(chunk)]
    return [row]


def prepare(args, stream):
    rows = [json.loads(line) for line in args.manifest.read_bytes().splitlines()]
    if not rows:
        return 1
    info = os.fstat(stream.fileno())
    if info.st_size:
        stream.seek(info.st_size - 1)
        if stream.read(1) != b"\n":
            return 1
    cursor = [info.st_dev, info.st_ino, info.st_size]
    progress, previous_row = previous_part(args.previous, args.session, cursor) if args.previous else (None, None)
    attempt = dict(session=args.session, generation=args.generation, cursor=cursor,
                   token=str(uuid.uuid4()), progress=progress, part=None)
    rows = choose_rows(attempt, rows, previous_row)
    output = message(attempt, rows).encode("utf-8")
    if len(output) > BATCH_BYTES:
        return 1
    with args.attempt.open("wb") as record:
        record.write(json.dumps(attempt).encode() + b"\n")
        for row in rows:
            record.write(json.dumps(row, ensure_ascii=False).encode() + b"\n")
    sys.stdout.buffer.write(output + b"\n")
    return 0


TASK_NOTIFICATION = {"kind": "task-notification", "producer": "session-task"}


def notification_text(event, session):
    # Claude records a rewake that arrives while the model is still working
    # as a queued command attached to the running turn, not as a new turn.
    # Both forms put the same framed body into the conversation.
    if event.get("type") == "attachment":
        return queued_notification_text(event, session)
    if not (
        event.get("type") == "user"
        and event.get("sessionId") == session
        and event.get("isSidechain") is False
        and event.get("promptSource") == "system"
        and event.get("turnOrigin") == "task_notification"
        and event.get("origin") == TASK_NOTIFICATION
    ):
        return None
    # Claude Code 2.1.318 omits both fields on a native session-task
    # notification. If either is present, require the entire recorded form.
    identifiers = ("uuid", "parentUuid")
    if "rowSource" in event or "turnPromptId" in event:
        if event.get("rowSource") != "recorded" or "turnPromptId" not in event:
            return None
        identifiers += ("turnPromptId",)
    if any(str(uuid.UUID(event[field])) != event[field] for field in identifiers):
        return None
    if event["message"]["role"] != "user":
        return None
    content = event["message"]["content"]
    if isinstance(content, list) and len(content) == 1 and content[0].get("type") == "text":
        return content[0].get("text")
    return content if isinstance(content, str) else None


def queued_notification_text(event, session):
    attachment = event.get("attachment")
    if not (
        isinstance(attachment, dict)
        and event.get("sessionId") == session
        and event.get("isSidechain") is False
        and attachment.get("type") == "queued_command"
        and attachment.get("commandMode") == "task-notification"
        and attachment.get("rowSource") == "recorded"
        and attachment.get("origin") == TASK_NOTIFICATION
    ):
        return None
    if any(str(uuid.UUID(event[field])) != event[field] for field in ("uuid", "parentUuid")):
        return None
    prompt = attachment.get("prompt")
    return prompt if isinstance(prompt, str) else None


def confirm(args, stream):
    with args.attempt.open("rb") as record:
        attempt = json.loads(record.readline())
        manifest = record.read()
    if attempt.get("session") != args.session or attempt.get("generation") != args.generation:
        return 1
    device, inode, offset = attempt["cursor"]
    info = os.fstat(stream.fileno())
    if (info.st_dev, info.st_ino) != (device, inode) or not 0 <= offset <= info.st_size:
        return 1
    stream.seek(offset)
    rows = [json.loads(line) for line in manifest.splitlines()]
    if not rows:
        return 1
    body = message(attempt, rows)
    for line in stream:
        if not line.endswith(b"\n"):
            break
        try:
            event = json.loads(line)
            text = notification_text(event, args.session)
        except (AttributeError, KeyError, TypeError, ValueError):
            continue
        # The same Stop can also report watcher lifecycle details before the
        # batch. Compare the complete framed body and the native delimiters.
        if text and text.startswith(STOP_PREFIX) and text.endswith(body + STOP_SUFFIX):
            boundary = len(text) - len(body) - len(STOP_SUFFIX)
            if boundary == len(STOP_PREFIX) or text[boundary - 1] == "\n":
                record_receipt(args, attempt, rows, manifest, event["uuid"], presented_at(event))
                return 0
    return 1


def presented_at(event):
    # Claude stamps each transcript event when it enters the conversation.
    try:
        return int(datetime.fromisoformat(event["timestamp"].replace("Z", "+00:00")).timestamp())
    except (AttributeError, KeyError, TypeError, ValueError):
        return None


def record_receipt(args, attempt, rows, manifest, event, presented):
    progress = None
    if attempt["part"] is not None:
        _, stop = attempt["part"]
        if stop < len(rows[0]["body"]):
            progress = dict(row=row_identity(rows[0]), offset=stop, event=event)
    args.manifest.write_bytes(b"" if progress else manifest)
    if args.receipt:
        receipt = dict(session=args.session, generation=args.generation,
                       cursor=attempt["cursor"], event=event, progress=progress,
                       presented_at=presented)
        # Preserve the immutable attempted body until every part is confirmed.
        args.receipt.write_bytes(json.dumps(receipt).encode() + b"\n" + (manifest if progress else b""))
    print(event)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("prepare", "confirm"))
    parser.add_argument("session")
    parser.add_argument("generation")
    parser.add_argument("attempt", type=Path)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("--previous", type=Path)
    parser.add_argument("--receipt", type=Path)
    args = parser.parse_args()
    try:
        with transcript(json.load(sys.stdin), args.session) as stream:
            return prepare(args, stream) if args.action == "prepare" else confirm(args, stream)
    except (AttributeError, KeyError, OSError, TypeError, ValueError):
        return 1


if __name__ == "__main__":
    sys.exit(main())
