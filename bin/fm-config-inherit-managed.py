#!/usr/bin/env python3
"""Reconcile one shared config file, preserving any unowned local value.

Both sync routes use the existing per-item inheritance generation path. Older
remote put receipts prove the bytes they committed. The current receipt keeps
that ownership separate from the most recent remote request and records a
pending write before changing the file, so an interrupted write is retryable.
"""

from functools import cache
import json
from pathlib import Path
import runpy
import sys


BIN = Path(__file__).resolve().parent
sys.dont_write_bytecode = True
sys.path.insert(0, str(BIN))
import fm_config_defaults as defaults


MAX_BYTES = 1048576


class InheritanceError(Exception):
    pass


def read_file(path, label, missing_ok=True):
    try:
        record = defaults.read_file(path, max_bytes=MAX_BYTES, single_link=True)
    except OSError:
        raise InheritanceError(f"cannot read safe {label}") from None
    if record is None and not missing_ok:
        raise InheritanceError(f"{label} disappeared during sync")
    return record


def digest(content):
    return defaults.digest(content) if content is not None else None


@cache
def language_tag():
    return runpy.run_path(str(BIN / "fm-configuration.py"))["language_tag"]


def effective_digest(item, content):
    if item == "status-archive":
        enabled = content is not None and content.partition(b"\n")[0] != b"off"
        return digest(b"enabled" if enabled else b"disabled")
    if item == "supervision-host-off":
        return digest(b"present" if content is not None else None)
    if item == "language":
        try:
            language = content.decode("utf-8").strip() if content is not None else ""
            return digest(language_tag()(language).encode("ascii") if language else None)
        except ValueError:
            return digest(content)
    if content is not None and item.endswith(".json"):
        try:
            content = json.dumps(json.loads(content), sort_keys=True, allow_nan=False).encode()
        except (ValueError, RecursionError):
            pass
    return digest(content)

def reconcile(destination, desired, generation, factory_hash):
    receipt_path = defaults.inheritance_receipt(destination.parent, destination.name)
    staged = receipt_path.with_suffix(".pending")
    try:
        receipt = defaults.read_inheritance_receipt(receipt_path)
    except OSError as error:
        raise InheritanceError(str(error)) from None
    previous = receipt.copy()
    current = read_file(destination, "secondmate setting")
    data, info = current if current is not None else (None, None)
    wanted, existing = digest(desired), digest(data)
    if generation is not None:
        last_generation, last_wanted = receipt.get("remote", (0, None))
        if generation < last_generation:
            raise InheritanceError("inheritance write generation is superseded")
        if generation == last_generation and wanted != last_wanted:
            raise InheritanceError("inheritance generation conflicts with its committed payload")
        receipt["remote"] = [generation, wanted]

    recovered_write = False
    if "pending" in receipt:
        identity = [info.st_dev, info.st_ino] if info else [0, 0]
        if receipt["pending"] == [existing, *identity]:
            receipt["owned"] = existing
            recovered_write = True
        del receipt["pending"]
    staged.unlink(missing_ok=True)

    if existing is not None and existing == factory_hash:
        receipt["owned"] = existing

    operator_owned = current is not None and receipt.get("owned") != existing
    if wanted == existing:
        receipt.pop("divergence", None)
        if receipt != previous or (desired is not None and not receipt_path.exists()):
            defaults.write_inheritance_receipt(receipt_path, receipt)
        return "pushed" if recovered_write else "unchanged"

    if operator_owned:
        expected = effective_digest(destination.name, desired)
        actual = effective_digest(destination.name, data)
        if expected == actual:
            receipt.pop("divergence", None)
            if receipt != previous or not receipt_path.exists():
                defaults.write_inheritance_receipt(receipt_path, receipt)
            return "unchanged"
        episode = [expected, actual]
        new_warning = receipt.get("divergence") != episode
        receipt["divergence"] = episode
        if receipt != previous:
            defaults.write_inheritance_receipt(receipt_path, receipt)
        return "diverged" if new_warning else "skipped"

    receipt.pop("divergence", None)
    identity = [0, 0]
    if desired is not None:
        defaults.write_new(staged, desired)
        staged_info = staged.lstat()
        identity = [staged_info.st_dev, staged_info.st_ino]
    receipt["pending"] = [wanted, *identity]
    defaults.write_inheritance_receipt(receipt_path, receipt)

    now = read_file(destination, "secondmate setting")
    signature = defaults.signature
    if bool(current) != bool(now) or (current and signature(info) != signature(now[1])):
        del receipt["pending"]
        defaults.write_inheritance_receipt(receipt_path, receipt)
        staged.unlink(missing_ok=True)
        raise InheritanceError("secondmate setting changed during sync")
    if desired is None:
        destination.unlink()
    else:
        staged.replace(destination)
    defaults.sync_dir(destination.parent)
    del receipt["pending"]
    receipt["owned"] = wanted
    defaults.write_inheritance_receipt(receipt_path, receipt)
    return "removed" if desired is None else "pushed"


def apply(destination, source, generation):
    desired = read_file(source, "primary setting", missing_ok=False)[0] if source else None
    config = destination.parent
    if desired is None:
        try:
            config.lstat()
        except FileNotFoundError:
            return "unchanged"
    with defaults.config_ownership(config) as (_, factory_managed):
        return reconcile(destination, desired, generation, factory_managed.get(destination.name))


def main():
    dest, source, *generation = sys.argv[1:]
    try:
        print(apply(Path(dest), Path(source) if source else None, int(generation[0]) if generation else None))
    except InheritanceError as error:
        print(f"error: {Path(dest).name}: {error}", file=sys.stderr)
        return 1
    except OSError:
        print(f"error: {Path(dest).name}: cannot reconcile inherited setting", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
