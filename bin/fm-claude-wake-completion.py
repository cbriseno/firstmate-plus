#!/usr/bin/env python3
"""Claude UserPromptSubmit hook for background wake commands.

Usage: fm-claude-wake-completion.py WAKE_EXECUTABLE < hook-payload.json
The registration names an executable whose output-free success is routine.
Claude's transcript binds the completion to a direct call and its output.
Missing proof, failed commands and output that still needs reading pass through.
Prints quiet only after a verified routine completion.
"""

import json
import os
from pathlib import Path
import re
import shlex
import stat
import sys
import xml.etree.ElementTree as ET


TRANSCRIPT_WINDOW = 2 * 1024 * 1024
EMPTY_SUCCESS = b"\n[exited with code 0]\n"


def wake_command(command, cwd, executable):
    if "\n" in command or "\r" in command:
        return False
    argv = shlex.split(command)
    if argv[:1] == ["bash"]:
        argv = argv[1:]
    return (argv and "/" in argv[0] and (cwd / argv[0]).resolve() == executable
            and all(re.fullmatch(r"[A-Za-z0-9_.,:-]+", arg) for arg in argv[1:]))


def native_call(transcript, session, tool, task, output, executable):
    with transcript.open("rb") as stream:
        start = max(0, stream.seek(0, os.SEEK_END) - TRANSCRIPT_WINDOW)
        stream.seek(start)
        if start:
            stream.readline(TRANSCRIPT_WINDOW)
        recent = stream.read(TRANSCRIPT_WINDOW)
    tool_key = tool.encode()
    result_seen = False
    for line in reversed(recent.splitlines()):
        if tool_key not in line:
            continue
        record = json.loads(line)
        if record.get("sessionId") != session:
            continue
        message = record.get("message", {})
        for item in message.get("content", []):
            if not isinstance(item, dict):
                continue
            if record.get("type") == "user" and item.get("tool_use_id") == tool:
                result = record.get("toolUseResult", {})
                result_seen = (item.get("type") == "tool_result"
                               and result.get("backgroundTaskId") == task
                               and result.get("backgroundOutputPath") == str(output))
            elif result_seen and record.get("type") == "assistant" and item.get("id") == tool:
                return (item.get("type") == "tool_use" and item.get("name") == "Bash"
                        and wake_command(item["input"]["command"], Path(record["cwd"]), executable))
    return False


def routine_completion(payload, executable):
    prompt = payload.get("prompt", "").strip()
    if (not prompt.startswith("<task-notification>") or payload.get("hook_event_name") != "UserPromptSubmit"
            or "cursor_version" in payload):
        return False
    event = ET.fromstring(prompt)
    if [child.tag for child in event] != ["task-id", "tool-use-id", "output-file", "status", "summary"]:
        return False
    if (event.attrib or (event.text or "").strip()
            or any(child.attrib or len(child) or (child.tail or "").strip() for child in event)):
        return False
    task, tool, output, status, _ = (child.text for child in event)
    session = payload["session_id"]
    if (status != "completed" or not re.fullmatch(r"[a-zA-Z0-9]+", task)
            or not re.fullmatch(r"toolu_[a-zA-Z0-9]+", tool)
            or not re.fullmatch(r"[a-f0-9-]{36}", session)):
        return False
    transcript = Path(payload["transcript_path"])
    output = Path(output)
    if (not transcript.is_absolute() or transcript.name != session + ".jsonl" or not transcript.is_file()
            or not output.is_absolute() or output.parts[-3:] != (session, "tasks", task + ".output")):
        return False
    if not native_call(transcript, session, tool, task, output, executable):
        return False
    fd = os.open(output, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        return (stat.S_ISREG(os.fstat(stream.fileno()).st_mode)
                and stream.read(len(EMPTY_SUCCESS) + 1) == EMPTY_SUCCESS)


if __name__ == "__main__":
    try:
        quiet = routine_completion(json.load(sys.stdin), Path(sys.argv[1]).resolve(strict=True))
    except (AttributeError, IndexError, KeyError, OSError, TypeError, ValueError, ET.ParseError, RuntimeError):
        quiet = False
    if quiet:
        print("quiet")
