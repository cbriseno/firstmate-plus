"""Verify live local peer identity and exercise Darwin's ABI under a fixture."""

import ctypes
import os
from pathlib import Path
import socket
import struct
import sys
import tempfile
from unittest import mock

import fm_codex_process as process


if sys.platform in ("linux", "darwin"):
    # The filesystem path is short even when the worker's TMPDIR is deep.
    with tempfile.TemporaryDirectory(prefix="fm-cn-peer.", dir="/tmp") as directory:
        with socket.socket(socket.AF_UNIX) as listener, socket.socket(socket.AF_UNIX) as client:
            address = str(Path(directory) / "peer.sock")
            listener.bind(address)
            listener.listen(1)
            client.connect(address)
            assert process.peer_identity(client) == (os.getpid(), os.geteuid())
    first = process.process_info(os.getpid())
    assert first[:2] == (os.getppid(), os.geteuid()) and first == process.process_info(os.getpid())
    assert os.path.samefile(process.native_image(os.getpid()), sys.executable)


class Peer:
    def getsockopt(self, level, option, size):
        assert (level, option, size) == (0, 2, 4), "Darwin queried Linux SO_PEERCRED"
        return struct.pack("i", 703)

    def fileno(self):
        return 13


class Lib:
    def __init__(self):
        self.denied = False
        self.birth_usec = 432100

    def getpeereid(self, fd, uid, gid):
        assert fd == 13
        if self.denied:
            return -1
        uid._obj.value = 501
        gid._obj.value = 20
        return 0

    def proc_pidinfo(self, pid, flavor, arg, dest, size):
        assert (pid, flavor, arg.value, size) == (703, 3, 0, 136)
        if self.denied:
            return 0
        raw = bytearray(size)
        struct.pack_into("@IIIII", raw, 4, 2, 0, 703, 22, 501)
        struct.pack_into("@QQ", raw, 120, 1796000000, self.birth_usec)
        ctypes.memmove(dest, bytes(raw), size)
        return size

    def proc_pidpath(self, pid, dest, size):
        assert pid == 703 and size >= 1024
        if self.denied:
            return 0
        dest.value = b"/fixture/codex"
        return len(dest.value)


lib = Lib()
with mock.patch.object(process.sys, "platform", "darwin"), mock.patch.object(process.ctypes, "CDLL", return_value=lib):
    assert process.peer_identity(Peer()) == (703, 501)
    assert process.native_image(703) == Path("/fixture/codex")
    before = process.process_info(703)
    assert before == (22, 501, "1796000000.432100")
    lib.birth_usec += 1
    assert process.process_info(703) != before, "reused PID shared the same birth identity"
    lib.denied = True
    for check, arg in ((process.process_info, 703), (process.native_image, 703),
                       (process.peer_identity, Peer())):
        try:
            check(arg)
        except ValueError:
            pass
        else:
            raise AssertionError("permission denial granted identity")
