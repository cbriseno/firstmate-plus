#!/usr/bin/env python3
"""Apply checkout defaults to a home config directory.

Usage: python3 -I bin/fm-config-defaults.py <checkout> <config-dir>
       python3 -I bin/fm-config-defaults.py <checkout> <config-dir> --replaceable <setting>

The bundle is defaults/config/<setting> using the same names and formats as
local config. An absent bundle is supported for checkouts before this feature.
The private .fm-defaults directory stores ownership fingerprints and stages a
single pending publication. Warnings identify settings without printing values.
The inheritance reconciler and preference editor share the ownership lock.
The inherited destination is reconciled by its primary.
"""

import argparse
from pathlib import Path
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
from fm_config_defaults import NAME, apply, replaceable, warn


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("checkout", type=Path)
    parser.add_argument("config", type=Path)
    parser.add_argument("--replaceable", metavar="SETTING")
    args = parser.parse_args()
    if args.replaceable is not None:
        if not NAME.fullmatch(args.replaceable):
            parser.error("invalid setting name")
        try:
            return int(not replaceable(args.config, args.replaceable))
        except OSError:
            return 1
    try:
        return apply(args.checkout / "defaults/config", args.config)
    except OSError as error:
        warn("application incomplete", error.strerror or str(error))
        return 1


if __name__ == "__main__":
    sys.exit(main())
