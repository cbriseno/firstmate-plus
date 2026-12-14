#!/usr/bin/env python3
"""Resolve the lane policy and emit the two optional per-core load limits."""

import re
import sys
from pathlib import Path

from fm_config_defaults import read_file


NAME = "lane-capacity-policy"
KEYS = ("max-load1-per-core", "max-load5-per-core")


def read_policy(config):
    local = config / NAME
    factory = Path(__file__).resolve().parent.parent / "defaults" / "config" / NAME
    for path, label in ((local, "config"), (factory, "defaults/config")):
        try:
            record = read_file(path)
            if record is None:
                continue
            values = {}
            for number, line in enumerate(record[0].decode("utf-8").splitlines(), 1):
                words = line.split("#", 1)[0].split()
                if not words:
                    continue
                key = words[0]
                if key not in KEYS or key in values:
                    raise ValueError(f"line {number}: unexpected or repeated key")
                if (len(words) != 2
                        or not re.fullmatch(r"[0-9]+(?:\.[0-9]+)?", words[1])
                        or not 0 < float(words[1]) < float("inf")):
                    raise ValueError(f"line {number}: {key} needs a positive number")
                values[key] = words[1]
            return " ".join(values.get(key, "-") for key in KEYS)
        except (OSError, UnicodeError) as error:
            raise ValueError(f"{label}/{NAME}: unreadable") from error
        except ValueError as error:
            raise ValueError(f"{label}/{NAME}: {error}") from error
    return "absent"


if __name__ == "__main__":
    try:
        print(read_policy(Path(sys.argv[1])))
    except ValueError as error:
        sys.exit(str(error))
