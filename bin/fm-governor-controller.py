#!/usr/bin/env python3
"""Keep the installed governor in control while heavy units are present.

  fm-governor-controller.py          Start or recover the shared controller.
  fm-governor-controller.py FD       Internal detached controller, with election lock.

The controller owns the same flock historical holders try for each pass.
Without a controller the flock is released and holders can tick as usual.
"""
import os
from pathlib import Path
import runpy
import signal
import stat
import subprocess
import sys
import time

import fm_governor as gov


ENTRY = Path(__file__).resolve()


def heavy_records(root):
    return any(path.name.split("-", 1)[0] in gov.HEAVY for path in (root / "units").glob("*.json"))


def recover(root):
    if time.time() - gov.read_json(root / "state.json", {}).get("at", 0) < gov.timing("lock_rescue"):
        return
    owner = gov.read_json(root / "controller.json", {})
    pid, identity = owner.get("pid"), owner.get("identity")
    if not pid or identity is None or not gov.process_stopped(pid):
        return
    observed = gov.processes().get(pid)
    if observed and observed[1] == "T" and observed[4] == identity:
        try:
            os.kill(pid, signal.SIGCONT)
        except ProcessLookupError:
            pass


def ensure(root):
    profile, _ = gov.profile_source()
    if profile is None or not heavy_records(root):
        return
    info = root.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o022:
        raise ValueError(f"unsafe governor pool directory: {root}")
    try:
        election = gov.Lock(root / "controller.lock", blocking=False)
    except BlockingIOError:
        recover(root)
        return
    try:
        fd = election.handle.fileno()
        proc = subprocess.Popen([sys.executable, "-B", str(ENTRY), str(fd)], pass_fds=(fd,),
                                start_new_session=True, stdin=subprocess.DEVNULL,
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        row = gov.processes().get(proc.pid)
        if row:
            gov.write_json(root / "controller.json", {"pid": proc.pid, "identity": row[4]})
    finally:
        election.close()


def control_path(root):
    legacy = root / "control.lock"
    # Installed-path binding can fence the historical pathname while retaining
    # its flock inode under installed-control.lock. Use that inode either way.
    if legacy.is_symlink() and os.readlink(legacy) == ".":
        return root / "installed-control.lock"
    return legacy


def implementation(root, namespace):
    binding_reader = namespace.get("installed_binding")
    binding = binding_reader(root) if binding_reader else None
    home = Path(binding["home"]) if binding else None
    cli = Path(binding["cli"]) if binding else ENTRY
    return cli.with_name("fm_governor.py"), home


def file_version(path):
    info = path.stat()
    return (path, info.st_dev, info.st_ino, info.st_mtime_ns, info.st_ctime_ns, info.st_size)


def control_loop(root):
    current = None
    namespace = vars(gov)
    control = None
    try:
        while heavy_records(root):
            path, home = implementation(root, namespace)
            try:
                if control is None:
                    control = gov.Lock(control_path(root), blocking=False)
                version = file_version(path)
                if version != current:
                    candidate = runpy.run_path(str(path))
                    # A checkout can replace the file while Python is loading it.
                    if file_version(path) != version:
                        continue
                    current, namespace = version, candidate
            except (BlockingIOError, FileNotFoundError, IsADirectoryError):
                time.sleep(gov.timing("queue_poll"))
                continue
            if home is not None and os.environ.get("FM_HOME") != str(home):
                os.environ["FM_HOME"] = str(home)
                os.environ.pop("FM_CONFIG_OVERRIDE", None)
            profile, _ = namespace["profile_source"]()
            if profile is None:
                return
            pass_args = [namespace["VERSION"]] if "VERSION" in namespace else []
            namespace["control_pass"](profile, root, *pass_args)
            time.sleep(namespace["timing"]("tick"))
    finally:
        if control is not None:
            control.close()


def main():
    root = gov.governor_dir()
    if len(sys.argv) == 1:
        ensure(root)
    else:
        # Do not leak the election lock to commands run during a pass.
        with os.fdopen(int(sys.argv[1]), "a") as election:
            os.set_inheritable(election.fileno(), False)
            control_loop(root)


if __name__ == "__main__":
    main()
