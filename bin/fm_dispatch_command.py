"""Own a single foreground command until exit, including across dispatcher loss.

Only trusted registered worker steps and verification commands use this process.
The caller passes an open lane descriptor and a fresh result descriptor. The
command has no access to the latter. Only the exit verdict is persisted.
"""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time


class Slot:
    """A job lock owned first by selection, then by the command's deadline holder."""

    def __init__(self, unit, lock, root, profile):
        self.lock = lock
        self.transferred = False
        self.description = {"unit": unit, "root": str(root.resolve()), "profile": profile}


@contextmanager
def reserve(home, task):
    """Use the governor's normal queue, without sleeping under the dispatch lock."""
    from fm_dispatch import Denial
    import fm_governor as governor
    root = governor.governor_dir()
    lock = slot = None
    try:
        try:
            profile, _ = governor.profile_source(isolated_home=home)
            if profile is None:
                result = None
            else:
                unit, lock = governor.new_unit("job", task, root)
                unit["owner_state"] = str(home / "state")
                if governor.wait_admission(profile, unit, root, quiet=True, once=True) is None:
                    result = slot = Slot(unit, lock, root, profile)
                else:
                    cause = unit.get("wait", {}).get("cause") or "waiting for a job slot"
                    result = Denial("machine", cause, "governor", "capacity-change")
        except (OSError, ValueError, subprocess.SubprocessError):
            result = Denial("machine", "job admission unavailable", "governor", "probe-recovery")
        yield result
    finally:
        if lock is not None:
            if slot is None or not slot.transferred:
                governor.remove_unit(root, unit["id"])
            lock.close()


def run_job(request, lease):
    # Isolated Python deliberately omits the script directory. Load the
    # governor alongside this trusted helper, never from the task checkout.
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import fm_governor as governor
    slot = request["slot"]
    unit, root, profile = slot["unit"], Path(slot["root"]), slot["profile"]
    os.environ["FM_GOVERNOR_DIR"] = str(root)
    try:
        try:
            os.nice(max(0, governor.PROFILES[profile]["nice"] - os.nice(0)))
        except OSError:
            pass
        env = dict(os.environ, FM_GOVERNOR_UNIT=unit["id"], FM_USAGE_PROFILE=profile,
                   FM_LOAD_ROOT_TASK=unit["owner"])

        def track(child):
            table = governor.processes()
            unit.update(holder=os.getpid(), pid=child.pid, identity=table.get(child.pid, (None,) * 5)[4])
            governor.save_unit(root, unit)

        execute(request["argv"], lease, request["timeout"], priority=governor.priority_args(profile),
                stdout=2, env=env, track=track,
                interval=governor.timing("tick"), tick=lambda: governor.tick(profile, root))
    finally:
        governor.remove_unit(root, unit["id"])


def execute(command, lease, timeout, *, priority=(), track=None, tick=None, interval=None, **options):
    # Keep the registered command available for its timeout policy even
    # when the host starts it through ionice or taskpolicy.
    with subprocess.Popen([*priority, *command], stdin=subprocess.DEVNULL, start_new_session=True,
                          pass_fds=(lease,), **options) as child:
        try:
            end = time.monotonic() + timeout
            if track:
                track(child)
            while True:
                remaining = end - time.monotonic()
                try:
                    output, _ = child.communicate(timeout=min(interval, remaining) if tick else remaining)
                    break
                except subprocess.TimeoutExpired:
                    if not tick or time.monotonic() >= end:
                        raise
                    tick()
        except BaseException as error:
            # The unreaped leader pins our private group. Never signal a PID
            # recovered from storage, a previous controller or a finished job.
            if child.returncode is None:
                try:
                    # Git removes its own temporary locks on TERM. Keep the
                    # leader unreaped until the group receives the hard stop,
                    # including any filter that ignored the first signal.
                    if isinstance(error, subprocess.TimeoutExpired) and Path(command[0]).name == "git":
                        os.killpg(child.pid, signal.SIGTERM)
                        time.sleep(0.25)
                except ProcessLookupError:
                    pass
                finally:
                    try:
                        os.killpg(child.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
            child.wait()
            raise
        if child.returncode:
            raise subprocess.CalledProcessError(child.returncode, command)
        return output


def main():
    lease, result = map(int, sys.argv[1:])
    request = json.load(sys.stdin.buffer)
    try:
        if "slot" in request:
            run_job(request, lease)
        else:
            execute(request["argv"], lease, request["timeout"], stdout=2)
        verdict = "0"
    except subprocess.TimeoutExpired:
        verdict = "timeout"
    except subprocess.CalledProcessError as error:
        verdict = str(error.returncode)
    except OSError:
        verdict = "unavailable"
    payload = (request["id"] + " " + verdict + "\n").encode("ascii")
    if os.write(result, payload) != len(payload):
        raise OSError("incomplete command receipt")
    os.fsync(result)


if __name__ == "__main__":
    main()
