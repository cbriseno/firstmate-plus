#!/usr/bin/env python3
"""Byte-exact row operations for fm-wake-drain.sh, under its queue lock."""

import hashlib
import json
import os
import re
import stat
from pathlib import Path
import sys


# Only the optional worker status attachment may be abbreviated. The five
# authoritative fields and the digest of the original row never change.
STATUS_BYTES = 2048
STATUS_KEY = re.compile(rb"([A-Za-z0-9_-][A-Za-z0-9_.-]{0,63})\.(?:status|turn-ended)")


def tail_text(data, size):
    return data[-size:].decode("utf-8", errors="ignore").encode("utf-8")


def status_preview(path, offset):
    """Read at most one window, even with a missing or obsolete checkpoint."""
    if offset < 0 or not STATUS_KEY.fullmatch(os.fsencode(path.name)):
        return b""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        return b""
    with os.fdopen(fd, "rb", buffering=0) as source:
        info = os.fstat(source.fileno())
        if not stat.S_ISREG(info.st_mode):
            return b""
        end = info.st_size
        if offset == end:
            return b""
        cold = offset == 0 or offset > end
        start = max(0 if cold else offset, end - STATUS_BYTES)
        source.seek(start)
        data = source.read(end - start)
    lines = [line for line in data.split(b"\n") if line.strip()]
    if not lines:
        return b""
    # A cold cursor cannot prove that previous lines are new. Preserve the
    # latest event and a retrieval path without advancing either cursor.
    if cold or start > offset:
        omitted = len(lines) > 1 or start > 0
        lines = lines[-1:]
    else:
        omitted = False
    preview = b" ".join(lines).translate(bytes.maketrans(b"\t\r\x00", b"   "))
    if omitted:
        prefix = b"Latest only (history: state/" + os.fsencode(path.name) + b"): "
        return prefix + tail_text(preview, STATUS_BYTES - len(prefix))
    return preview


def delivery_row(row):
    """Project a pre-upgrade oversized attachment without rewriting the queue."""
    fields = row[:-1].split(b"\t", 5)
    if len(fields) == 6 and fields[2] == b"signal" and len(fields[5]) > STATUS_BYTES:
        match = STATUS_KEY.fullmatch(fields[3])
        if match:
            fields[5] = b"Prior status snapshot omitted. Inspect state/" + match[1] + b".status."
            return b"\t".join(fields) + b"\n"
    return row


def delivery_context(fields, context):
    if fields[2] != b"signal" or len(context) <= STATUS_BYTES:
        return context
    match = STATUS_KEY.fullmatch(fields[3])
    if not match:
        return context
    more = b" ... Inspect state/" + match[1] + b".status for all open decisions.\n"
    return context[:STATUS_BYTES - len(more)].decode("utf-8", "ignore").encode("utf-8") + more


def delivery_digest(queue, actor, row):
    # A continuation pins the previous rendering by sequence and digest.
    # Separate status views so an upgrade cannot continue an old, unbounded
    # body. Hash the complete original row under either protocol.
    fields = row.split(b"\t", 4)
    status = (len(fields) == 5 and fields[2] == b"signal" and STATUS_KEY.fullmatch(fields[3]))
    version = b"fm-wake-status-v2" if status else b"fm-wake-delivery-v1"
    return row_digest(queue, actor, row, version)


def delivered_entry(queue, actor, row, entry):
    received = entry["body"].encode("utf-8")
    if entry["row_sha256"] == delivery_digest(queue, actor, row):
        return received.startswith(delivery_row(row))
    # An already delivered pre-upgrade body can still be acknowledged with
    # the original proof. A clipped body cannot claim that proof.
    return (received.startswith(row) and
            entry["row_sha256"] == row_digest(queue, actor, row, b"fm-wake-delivery-v1"))


def row_sequence(row):
    fields = row.split(b"\t", 2)
    return fields[1] if len(fields) > 1 else b""


def row_fields(row):
    fields = row[:-1].split(b"\t")
    if (not row.endswith(b"\n") or b"\x00" in row or b"\r" in row
            or len(fields) not in (5, 6) or not fields[0].isdigit()
            or not fields[1].isdigit() or fields[1].startswith(b"0")
            or fields[2] not in (b"signal", b"stale", b"check", b"heartbeat")
            or not fields[3]):
        raise ValueError("row has an invalid queue identity")
    return fields


def row_digest(queue, actor, row, protocol):
    digest = hashlib.sha256(protocol + b"\0" + actor.encode("ascii") + b"\0")
    digest.update(os.fsencode(queue.resolve()))
    digest.update(b"\0")
    digest.update(row)
    return digest.hexdigest()


def select(queue, sequence, snapshot, kind, key, fingerprint):
    selected = None
    with queue.open("rb") as source:
        for row in source:
            if row_sequence(row) != sequence:
                continue
            if selected is not None:
                raise ValueError("sequence is ambiguous")
            selected = row

    if selected is None:
        raise ValueError("sequence is no longer queued")
    fields = row_fields(selected)
    # Only main uses this protocol. Bind its proof to the queue location as
    # well as every stored byte, including any captured status and newline.
    fingerprint_now = row_digest(queue, "main", selected, b"fm-wake-scope-v1")
    if ((kind and fields[2:4] != [os.fsencode(kind), os.fsencode(key)])
            or (fingerprint and fingerprint_now != fingerprint)):
        raise ValueError("explicit row identity or fingerprint does not match")
    snapshot.write_bytes(selected)
    print(fingerprint_now)


def queue_rows(queue):
    try:
        with queue.open("rb") as source:
            yield from source
    except FileNotFoundError:
        return


def unique_sequences(queue):
    seen, ambiguous, complete = set(), set(), set()
    for row in queue_rows(queue):
        sequence = row_sequence(row)
        if sequence in seen:
            ambiguous.add(sequence)
        seen.add(sequence)
        if row.endswith(b"\n"):
            complete.add(sequence)
    return complete - ambiguous


def delivery_snapshot(queue, actor, complete_queue, source):
    unique = unique_sequences(complete_queue)
    for row in source:
        context = next(source, None)
        if context is None:
            raise ValueError("row is missing its status context line")
        if row_sequence(row) not in unique:
            continue
        try:
            fields = row_fields(row)
            context = delivery_context(fields, context)
            body = (delivery_row(row) + (context if context != b"\n" else b"")).decode("utf-8")
        except ValueError as error:
            print(f"wake delivery: {error}", file=sys.stderr)
            continue
        record = {
            "sequence": fields[1].decode("ascii"),
            "row_sha256": delivery_digest(queue, actor, row),
            "body": body,
        }
        # ASCII JSON on the wire round-trips UTF-8 even in a C locale.
        print(json.dumps(record, separators=(",", ":")))


def delivery_manifest(path):
    entries = {}
    with path.open(encoding="utf-8") as source:
        for line in source:
            entry = json.loads(line)
            if (not isinstance(entry, dict) or set(entry) != {"sequence", "row_sha256", "body"}
                    or any(not isinstance(value, str) for value in entry.values())
                    or not re.fullmatch(r"[1-9][0-9]*", entry["sequence"])
                    or not re.fullmatch(r"[0-9a-f]{64}", entry["row_sha256"])
                    or not entry["body"] or entry["sequence"] in entries):
                raise ValueError("invalid or duplicate delivery entry")
            entries[entry["sequence"]] = entry
    return entries


def delivery_retire(queue, actor, eligible, attempted, confirmed, remaining, retired, offered):
    attempt = delivery_manifest(attempted)
    confirmed_rows = delivery_manifest(confirmed)
    if any(attempt.get(seq) != entry for seq, entry in confirmed_rows.items()):
        raise ValueError("confirmation must match the complete attempted entry")
    unique = unique_sequences(queue)
    with eligible.open("rb") as current:
        allowed = {row_sequence(row) for row in current}
    with remaining.open("wb") as keep, retired.open("wb") as remove, offered.open("wb") as sent:
        for row in queue_rows(queue):
            sequence = row_sequence(row)
            seq = sequence.decode("ascii") if sequence.isdigit() else ""
            entry = attempt.get(seq)
            if (entry and sequence in unique and sequence in allowed
                    and row.endswith(b"\n")
                    and delivered_entry(queue, actor, row, entry)):
                sent.write(row)
                if seq in confirmed_rows:
                    remove.write(row)
                    continue
            keep.write(row)


def main():
    mode, queue, scope, *args = sys.argv[1:]
    queue = Path(queue)
    if mode == "status-preview":
        sys.stdout.buffer.write(status_preview(queue, int(scope)))
    elif mode == "select":
        target, *expected = args
        select(queue, scope.encode("ascii"), Path(target), *expected)
    elif mode == "omit":
        target, = map(Path, args)
        sequence = scope.encode("ascii")
        # The caller has validated a single match under the same lock.
        # Copy every other row as-is, including an incomplete final line.
        with queue.open("rb") as source, target.open("wb") as destination:
            for row in source:
                if row_sequence(row) != sequence:
                    destination.write(row)
    elif mode == "delivery-snapshot":
        complete_queue, = map(Path, args)
        delivery_snapshot(queue, scope, complete_queue, sys.stdin.buffer)
    elif mode == "delivery-retire":
        delivery_retire(queue, scope, *map(Path, args))
    else:
        raise ValueError("invalid internal mode")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError) as error:
        sys.exit(f"wake drain: {error}")
