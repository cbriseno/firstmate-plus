"""Kernel process and Unix peer observations for Codex's local adapters."""

import ctypes
import json
import os
from pathlib import Path
import socket
import stat
import subprocess
import struct
import sys
import tempfile


def worker_identity(pid):
    """Birth and boot identity saved in a worker activity receipt."""
    if sys.platform == "darwin":
        started = subprocess.check_output(["ps", "-p", str(pid), "-o", "lstart="],
                                          env=dict(os.environ, LC_ALL="C"), text=True, timeout=3).strip()
        boot = subprocess.check_output(["sysctl", "-n", "kern.bootsessionuuid"], text=True, timeout=3).strip()
        if not started or not boot:
            raise ValueError("cannot identify process")
        return [boot, started]
    proc = Path("/proc") / str(pid)
    fields = (proc / "stat").read_text().rsplit(")", 1)[1].split()
    if fields[0] in ("Z", "X"):
        raise ValueError("process exited")
    return [Path("/proc/sys/kernel/random/boot_id").read_text().strip(), fields[19],
            os.readlink(proc / "ns/pid")]


def native_image(pid):
    if sys.platform == "linux":
        return Path("/proc") / str(pid) / "exe"
    if sys.platform == "darwin":
        path = ctypes.create_string_buffer(4096)
        size = ctypes.CDLL("/usr/lib/libproc.dylib").proc_pidpath(pid, path, len(path))
        if size > 0 and path.value.startswith(b"/"):
            return Path(os.fsdecode(path.value))
    raise ValueError("unverifiable process executable")


def process_info(pid):
    """Return parent PID, effective UID and birth identity of a live process."""
    if pid <= 0:
        raise ValueError("invalid PID")
    if sys.platform == "linux":
        proc = Path("/proc") / str(pid)
        fields = (proc / "stat").read_text().rsplit(")", 1)[1].split()
        if fields[0] in ("Z", "X"):
            raise ValueError("process exited")
        return int(fields[1]), proc.stat().st_uid, fields[19]
    if sys.platform == "darwin":
        # XNU proc_info.h: PROC_PIDTBSDINFO, struct proc_bsdinfo (64-bit).
        layout = struct.Struct("@12I16s32s5IiQQ")
        data = ctypes.create_string_buffer(layout.size)
        lib = ctypes.CDLL("/usr/lib/libproc.dylib")
        size = lib.proc_pidinfo(pid, 3, ctypes.c_uint64(0), data, len(data))
        if size == layout.size:
            fields = layout.unpack(data.raw)
            status, observed, parent, uid = fields[1], fields[3], fields[4], fields[5]
            seconds, micros = fields[-2:]
            if observed == pid and status not in (0, 5) and seconds and micros < 1000000:
                return parent, uid, f"{seconds}.{micros:06}"
    raise ValueError("unverifiable process identity")


def peer_identity(connection):
    """PID and effective UID of this connected Unix peer."""
    if sys.platform == "linux":
        pid, uid, _ = struct.unpack("iII", connection.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
    elif sys.platform == "darwin":
        # XNU sys/un.h: SOL_LOCAL, LOCAL_PEERPID. getpeereid is libc's
        # supported accessor for the local peer's effective UID and GID.
        pid, = struct.unpack("i", connection.getsockopt(0, 0x002, 4))
        uid, gid = ctypes.c_uint(), ctypes.c_uint()
        if ctypes.CDLL(None).getpeereid(connection.fileno(), ctypes.byref(uid), ctypes.byref(gid)):
            raise ValueError("unverifiable Unix peer credentials")
        uid = uid.value
    else:
        raise ValueError("unverifiable Unix peer")
    if pid <= 0:
        raise ValueError("unverifiable Unix peer PID")
    return pid, uid


def selection_path(state, pid, birth):
    if not state.is_absolute() or pid <= 0:
        raise ValueError("invalid Codex selection location")
    if sys.platform == "linux":
        boot = Path("/proc/sys/kernel/random/boot_id").read_text().strip()
        birth = f"{boot}.{birth}"
    return state / f".codex-native-selection.{pid}.{birth}"


def record_selection(state, pid):
    """Publish the launcher choice before the thread or its Stop hook exists."""
    state.mkdir(parents=True, exist_ok=True)
    if state.is_symlink() or state.stat().st_uid != os.geteuid():
        raise ValueError("invalid Codex selection directory")
    _, uid, birth = process_info(pid)
    if uid != os.geteuid():
        raise ValueError("invalid Codex launch identity")
    path = selection_path(state, pid, birth)
    value = json.dumps({"schema": 1, "pid": pid, "birth": birth}, separators=(",", ":"))
    fd, temporary = tempfile.mkstemp(prefix=".codex-native-select.", dir=state)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as output:
            output.write(value)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)
    return path, value


def remove_selection(path, value):
    try:
        if not path.is_symlink() and path.read_text() == value:
            path.unlink()
    except FileNotFoundError:
        pass


def selected_owner(state, pid):
    """0 selects native, 1 has no live selection, 2 needs a reliable read."""
    try:
        _, uid, birth = process_info(pid)
        if uid != os.geteuid():
            return 1
        path = selection_path(state, pid, birth)
        if state.is_symlink():
            return 2
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        except FileNotFoundError:
            return 1
        with os.fdopen(fd, "rb") as source:
            info = os.fstat(source.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) != 0o600:
                return 2
            value = json.loads(source.read(513))
            if value != {"schema": 1, "pid": pid, "birth": birth}:
                return 2
        return 0
    except (OSError, ValueError, TypeError, KeyError, IndexError):
        return 2
