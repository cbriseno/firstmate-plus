"""Optional evidence from an explicitly registered independent verification program."""
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess
import tempfile


def read_regular(path):
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW), "rb") as stream:
        if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
            raise ValueError("expected a regular file")
        return stream.read()


def digest(data):
    return hashlib.sha256(data).hexdigest()


def unique(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("ambiguous verification report")
    return result


@dataclass(frozen=True)
class Evidence:
    home: Path
    task: str
    program: Path
    program_digest: str
    brief_digest: str

    @classmethod
    def pin(cls, home, task, program, *, brief=None):
        folder = home / "data" / task
        if not program.is_absolute() or not os.access(program, os.X_OK):
            raise ValueError("expected an absolute executable verification program")
        if folder.is_symlink() or (home / "data").is_symlink():
            raise ValueError("expected the task's own brief")
        if brief is None:
            brief = read_regular(folder / "brief.md")
        return cls(home, task, program, digest(read_regular(program)), digest(brief))

    @property
    def grant(self):
        return {"task": self.task, "brief": self.brief_digest, "program": self.program_digest}

    @property
    def folder(self):
        return self.home / "data" / self.task

    def current(self):
        try:
            return (not self.folder.is_symlink() and not self.folder.parent.is_symlink()
                    and digest(read_regular(self.folder / "brief.md")) == self.brief_digest)
        except (OSError, ValueError):
            return False

    def run(self, path, command, operation, bounded):
        phase, head = operation.removeprefix("recheck-").split(":", 1)
        original = read_regular(self.program)
        if digest(original) != self.program_digest or not self.current():
            raise ValueError("verification program or original brief changed")
        # Use the exact pinned executable. The worker never receives the
        # temporary report path. Its own stdout is not acceptance evidence.
        with tempfile.TemporaryDirectory(prefix="verification-", dir=path.parent) as name:
            directory = Path(name)
            program = directory / "check"
            program.write_bytes(original)
            program.chmod(0o700)
            env = dict(FM_CHECK_TASK=self.task, FM_CHECK_HEAD=head, FM_CHECK_PHASE=phase)
            report = directory / "report.json"
            if phase == "installed":
                env["FM_CHECK_REPORT"] = str(report)
            outcome = bounded(path, (str(program), *command[1:]), operation, extra_env=env)
            if outcome is not True or phase != "installed":
                return outcome, None
            if not report.is_file() or report.is_symlink():
                raise ValueError("installed verification supplied no regular evidence report")
            document = json.loads(read_regular(report), object_pairs_hook=unique)
            if (not isinstance(document, dict) or set(document) != {"task", "head", "requirements"}
                    or document["task"] != self.task or document["head"] != head):
                raise ValueError("verification report names a different delivery")
            rows = document["requirements"]
            if (not isinstance(rows, list) or not rows
                    or any(not isinstance(row, dict) or set(row) != {"text", "status", "evidence"}
                           or row["status"] != "fulfilled" or not isinstance(row["text"], str)
                           or not isinstance(row["evidence"], str) or not row["evidence"].strip()
                           for row in rows)):
                raise ValueError("verification needs explicit evidence for each fulfilled requirement")
            document.update(brief_sha256=self.brief_digest, verifier_sha256=self.program_digest)
            payload = json.dumps(document, sort_keys=True, ensure_ascii=True) + "\n"
            # Validate the very bytes to be published through the existing
            # owner of numbered requirements, including original intent.
            checked = directory / "checked.json"
            with checked.open("x", encoding="utf-8") as output:
                output.write(payload)
            self._validate(checked)
            return True, payload

    def _validate(self, checked):
        from fm_dispatch import home_environment
        if not self.current():
            raise ValueError("the original brief changed during verification")
        script = Path(__file__).with_name("fm-dod-lib.sh")
        command = """
            . "$1" || exit 1
            fm_brief_task_heading_present "$2" "## Captain's requirements" || exit 1
            fm_dod_accept_requirements "$2" "$3" ship
        """
        try:
            result = subprocess.run(["bash", "-c", command, "_", script, self.folder / "brief.md", checked],
                                    env=home_environment(self.home), capture_output=True, timeout=45)
        except subprocess.SubprocessError as exc:
            raise ValueError("requirement validation unavailable") from exc
        if result.returncode:
            raise ValueError("verification did not cover the original numbered requirements")

    def file(self, home, task, head, payload):
        """Install an exact acceptance once under the native work lock."""
        if (home, task) != (self.home, self.task) or not self.current():
            raise ValueError("the registered brief changed before closure")
        record = json.loads(payload, object_pairs_hook=unique)
        if not isinstance(record, dict) or (
                record.get("head"), record.get("task"), record.get("brief_sha256"), record.get("verifier_sha256")) != (
                head, self.task, self.brief_digest, self.program_digest):
            raise ValueError("evidence does not belong to this delivery")
        target = self.folder / "acceptance.json"
        data = payload.encode("utf-8")
        with tempfile.NamedTemporaryFile(dir=self.folder, prefix=".verified-") as temporary:
            temporary.write(data)
            temporary.flush()
            os.fsync(temporary.fileno())
            try:
                os.link(temporary.name, target)
            except FileExistsError:
                if read_regular(target) != data:
                    raise ValueError("existing acceptance requires review")
