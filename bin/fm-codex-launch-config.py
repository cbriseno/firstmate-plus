#!/usr/bin/env python3
"""Print one -c value per line for a managed Codex launch (primary or worker)."""

import json
import stat
import sys
from pathlib import Path


def read_windows(config_dir, checkout):
    name = "codex-context-windows.json"
    for path in (config_dir / name, checkout / "defaults" / "config" / name):
        try:
            path.lstat()
        except FileNotFoundError:
            continue
        try:
            if not stat.S_ISREG(path.stat().st_mode):
                raise ValueError("expected a regular file")
            with path.open(encoding="utf-8") as stream:
                windows = json.load(stream)
            if not isinstance(windows, dict):
                raise ValueError("expected a model-to-window object")
            for model, window in windows.items():
                if type(window) is not int or not 0 <= window <= 2**53 - 1:
                    raise ValueError(f"invalid context window for {model!r}")
            return windows
        except (OSError, ValueError) as error:
            raise ValueError(f"{path}: {error}") from error
    return {}


def main():
    config_dir, checkout, model = sys.argv[1:]
    try:
        windows = read_windows(Path(config_dir), Path(checkout))
    except (OSError, ValueError) as error:
        sys.exit(f"error: cannot read Codex context windows: {error}")

    window = windows.get(model)
    if window:
        print(f"model_context_window={window}")
    # A total-scope limit is clamped below the context window. Body scope
    # uses the supplied limit directly. Codex still protects its hard context
    # cap, even with the proactive and post-turn thresholds out of the way.
    print("model_auto_compact_token_limit=9223372036854775807")
    print('model_auto_compact_token_limit_scope="body_after_prefix"')
    print("model_post_turn_compact_threshold_percent=0")
    print("features.async_compaction=false")


if __name__ == "__main__":
    main()
