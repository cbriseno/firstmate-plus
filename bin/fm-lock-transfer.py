"""Check a live successor against the existing Extensions launch."""

import base64
import os
from pathlib import Path
import shlex
import subprocess
import sys

# Lock release loads this file by path, which can leave its directory off sys.path.
bin_dir = str(Path(__file__).resolve().parent)
if bin_dir not in sys.path:
    sys.path.insert(0, bin_dir)

from fm_codex_process import selected_owner


class Refusal(ValueError):
    """A refusal with a fixed diagnostic safe to report to the caller."""


def locate(home, pid):
    return subprocess.check_output(
        ["bash", str(Path(__file__).with_name("fm-overseer-primary.sh")), "--locate", str(pid)],
        env={**os.environ, "FM_HOME": str(home)}, text=True, timeout=12,
    ).strip()


def verify(home, mark, old, new, owner, successor, *, thread=None, ready=False,
           qualified=False, expected_anchor=None):
    if (mark.parent != home / "state" or not mark.name.startswith("relay-start.")
            or mark.is_symlink() or not mark.is_file() or mark.read_text() != "started"):
        raise Refusal("the official relay command has not marked this attempt started")
    new_backend, _, new = new.partition(" ")
    next_session, _, incoming_pane = new.partition(":")
    if new_backend != "herdr" or not next_session or not incoming_pane:
        raise Refusal("the harnesses must occupy distinct panes in the relay session")
    prefix = f"herdr {next_session}:"
    outgoing_pane = old[len(prefix):] if old.startswith(prefix) else ""
    if thread is None and (not outgoing_pane or outgoing_pane == incoming_pane):
        raise Refusal("the harnesses must occupy distinct panes in the relay session")
    launches = []
    for record in mark.parent.glob("relay-launch.*"):
        if record.is_symlink() or not record.is_file():
            continue
        try:
            pane, role, pid, started = base64.urlsafe_b64decode(record.suffix[1:] + "===").decode().split("\0")
        except ValueError:
            continue
        if pane != incoming_pane and (thread is not None or pane == outgoing_pane) and role == "0" and pid.isdecimal():
            lines = record.read_text().splitlines()
            if lines[:3] == [incoming_pane, str(mark), started]:
                launches.append((pane, pid, started, [line for line in lines[3:] if line.startswith("thread=")]))
    if len(launches) != 1:
        raise Refusal("the panes and marker do not identify one existing primary relay")
    pane, pid, started, threads = launches[0]
    current = subprocess.check_output(["ps", "-o", "lstart=", "-p", pid],
                                      env=dict(os.environ, LC_ALL="C", TZ="UTC"), text=True, timeout=5)
    if not started or current.rstrip("\n") != started:
        raise Refusal("the outgoing process recorded at launch changed")
    if thread is not None and locate(home, pid) != prefix + pane:
        raise Refusal("the live outgoing process is no longer in its recorded pane")
    if thread is not None and threads and threads != [f"thread={thread}"]:
        raise Refusal("the launch names a different outgoing Codex thread")
    # Consent runs the actual wait-release command inside the successor. The
    # marker alone remains present even when that command times out or is killed.
    table = subprocess.check_output(["ps", "-axww", "-o", "pid=", "-o", "ppid=", "-o", "command="],
                                    text=True, timeout=5)
    rows = (line.split(None, 2) for line in table.splitlines())
    processes = {int(pid): (int(parent), command) for pid, parent, command in
                 (row for row in rows if len(row) == 3)}

    def ancestry(child):
        while child in processes and child > 1:
            yield child
            child = processes[child][0]

    def descends_from(child, ancestor):
        return ancestor in ancestry(child)

    if (thread is None or not threads) and not (descends_from(owner, int(pid)) or descends_from(int(pid), owner)):
        raise Refusal("the launch belongs to a different outgoing process")
    if ready:
        anchor = expected_anchor if qualified else successor
        if not descends_from(anchor, successor):
            raise Refusal("the successor anchor moved away from its recorded foreground process")
        return anchor
    anchors = set()
    for candidate, (_, command) in processes.items():
        if not command.endswith("fm-lock.sh wait-release"):
            continue
        try:
            argv = shlex.split(command)
        except ValueError:
            continue
        if len(argv) not in (2, 3) or (len(argv) == 3 and Path(argv[0]).name != "bash"):
            continue
        if (argv[-2:] in (["bin/fm-lock.sh", "wait-release"], [str(home / "bin/fm-lock.sh"), "wait-release"])
                and descends_from(candidate, successor)):
            if not qualified:
                return successor
            # A qualified Codex launch has a foreground launcher and a
            # separate server. The wait runs under the server that will claim
            # the lock. Older or direct successors wait under their own anchor.
            anchor = successor
            for parent in ancestry(candidate):
                selection = selected_owner(home / "state", parent)
                if selection == 2:
                    raise Refusal("the successor's Codex selection is unverified")
                if selection == 0:
                    anchor = parent
                    break
                if parent == successor:
                    break
            anchors.add(anchor)
    if len(anchors) == 1:
        anchor = anchors.pop()
        if expected_anchor is None or anchor == expected_anchor:
            return anchor
    raise Refusal("this successor is not running the official lock wait")


if __name__ == "__main__":
    try:
        home, mark, outgoing, incoming, owner, successor = sys.argv[1:]
        verify(Path(home), Path(mark), outgoing, incoming, int(owner), int(successor))
    except ValueError as error:
        sys.exit(f"lock transfer: {error}")
    except (OSError, subprocess.SubprocessError):
        sys.exit("lock transfer: could not verify the existing relay and live processes")
