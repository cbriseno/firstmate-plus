"""Optional desktop CPU reserve, applied only inside a Firstmate launcher.

The launcher narrows its own allowed CPUs on Linux. No controller enumerates
the user's processes. Existing sessions and the invoking shell keep their mask.
"""
import os
from pathlib import Path
import sys


def setting(config):
    if not config or os.environ.get("FM_USAGE_PROFILE") == "off":
        return ""
    path = Path(config) / "desktop-reserve"
    try:
        if path.is_symlink() or not path.is_file() or path.stat().st_size > 64:
            return ""
        value = path.read_text(encoding="ascii").strip()
        return value if value in ("one", "half") else ""
    except (OSError, ValueError):
        return ""


def background_cpus(available, logical, mode):
    """Bound width by host size. A nested launcher never halves its parent again."""
    if mode not in ("one", "half") or not available:
        return set(available)
    width = max(1, logical - 1 if mode == "one" else logical // 2)
    return set(sorted(available)[-width:])


def apply(mode, *, adjust_priority=True):
    """Return an optional program prefix. Only affect this process and its children."""
    if mode not in ("one", "half"):
        return []
    if adjust_priority:
        try:
            os.nice(max(0, 15 - os.nice(0)))
        except (AttributeError, OSError):
            pass
    if sys.platform == "linux":
        try:
            current = os.sched_getaffinity(0)
            cpus = background_cpus(current, os.cpu_count() or len(current), mode)
            if cpus and cpus != current:
                os.sched_setaffinity(0, cpus)
        except (AttributeError, OSError, ValueError):
            pass
        if os.access("/usr/bin/ionice", os.X_OK):
            return ["/usr/bin/ionice", "-t", "-c", "3"]
    if sys.platform == "darwin" and os.access("/usr/sbin/taskpolicy", os.X_OK):
        return ["/usr/sbin/taskpolicy", "-b"]
    return []


def receiver_setting():
    """Resolve the receiving account's policy before creating an isolated test home."""
    try:
        import fm_governor
        return setting(fm_governor.home_config())
    except (ImportError, OSError, ValueError):
        return ""


if __name__ == "__main__":
    if sys.argv[1:] == ["--receiver"]:
        print(receiver_setting())
    elif len(sys.argv) >= 3:
        primary = sys.argv[1] == "--primary"
        args = sys.argv[2:] if primary else sys.argv[1:]
        if len(args) < 2:
            sys.exit(2)
        # Keep the primary's turn and wake handling ahead of its own workers.
        command = apply(setting(args[0]), adjust_priority=not primary) + args[1:]
        os.execvp(command[0], command)
    else:
        sys.exit(2)
