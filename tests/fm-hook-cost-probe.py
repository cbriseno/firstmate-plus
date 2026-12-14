#!/usr/bin/env python3
"""Measure what one harness hook invocation costs in processes and CPU.

Usage: fm-hook-cost-probe.py [--runs N] [--stdin FILE] [--timeout S] -- CMD [ARG...]

Runs CMD once under `strace -f` to count every process the invocation
creates, including detached descendants, and N more times as a child
subreaper to sum the user and system CPU of the whole process tree.
Prints one line: `processes=<n> execs=<n> cpu_ms=<median> wall_ms=<median>`.
`processes` counts the invocation's own process plus every fork, vfork and
non-thread clone; `execs` counts successful program executions.

Exit 3 when the host has no process tracer (strace is Linux-only; the
callers report that as an explicit capability skip), 1 on any other failure.
Python 3.9 standard library only.
"""
import argparse
import ctypes
import os
import re
import resource
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

PR_SET_CHILD_SUBREAPER = 36
CALL = re.compile(r'^\d+\s+(?:<\.\.\. )?(clone3?|v?fork|execve)\b(.*)$')


def count_processes(command, data, timeout):
    strace = shutil.which('strace')
    if not strace or not sys.platform.startswith('linux'):
        return None
    with tempfile.TemporaryDirectory() as scratch:
        trace = os.path.join(scratch, 'trace')
        subprocess.run([strace, '-f', '-qq', '-e', 'trace=clone,clone3,fork,vfork,execve',
                        '-e', 'signal=none', '-o', trace, *command],
                       input=data, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                       timeout=timeout, check=False)
        forks = execs = 0
        with open(trace, encoding='utf-8', errors='replace') as lines:
            for line in lines:
                match = CALL.match(line)
                if not match:
                    continue
                name, rest = match.groups()
                if line.split(None, 1)[1].startswith('<...'):
                    # A resumed call: count it here only for its result.
                    if name == 'execve' and re.search(r'= 0$', rest.strip()):
                        execs += 1
                    continue
                if name == 'execve':
                    if re.search(r'= 0$', rest.strip()):
                        execs += 1
                    continue
                if 'CLONE_THREAD' in rest:
                    continue
                if re.search(r'= -1 ', rest):
                    continue
                forks += 1
    return forks + 1, execs


def tree_cpu(command, data, timeout):
    """Run once as a subreaper and return (cpu_ms, wall_ms) of the whole tree."""
    read, write = os.pipe()
    pid = os.fork()
    if pid == 0:
        try:
            os.close(read)
            libc = ctypes.CDLL(None, use_errno=True)
            libc.prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0)
            started = time.monotonic()
            subprocess.run(command, input=data, stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, timeout=timeout, check=False)
            deadline = time.monotonic() + timeout
            while time.monotonic() < deadline:
                try:
                    reaped, _ = os.waitpid(-1, os.WNOHANG)
                except ChildProcessError:
                    break
                if reaped == 0:
                    time.sleep(0.005)
            wall = (time.monotonic() - started) * 1000
            usage = resource.getrusage(resource.RUSAGE_CHILDREN)
            cpu = (usage.ru_utime + usage.ru_stime) * 1000
            os.write(write, f'{cpu:.3f} {wall:.3f}'.encode())
        finally:
            os._exit(0)
    os.close(write)
    with os.fdopen(read) as stream:
        text = stream.read()
    os.waitpid(pid, 0)
    cpu, wall = text.split()
    return float(cpu), float(wall)


def main():
    parser = argparse.ArgumentParser(add_help=True)
    parser.add_argument('--runs', type=int, default=5)
    parser.add_argument('--stdin')
    parser.add_argument('--timeout', type=float, default=60)
    parser.add_argument('command', nargs=argparse.REMAINDER)
    options = parser.parse_args()
    command = options.command[1:] if options.command[:1] == ['--'] else options.command
    if not command:
        parser.error('a command is required')
    data = b''
    if options.stdin:
        with open(options.stdin, 'rb') as source:
            data = source.read()
    counted = count_processes(command, data, options.timeout)
    if counted is None:
        print('no process tracer on this host', file=sys.stderr)
        return 3
    cpus, walls = [], []
    for _ in range(max(options.runs, 0)):
        cpu, wall = tree_cpu(command, data, options.timeout)
        cpus.append(cpu)
        walls.append(wall)
    cpu = statistics.median(cpus) if cpus else 0
    wall = statistics.median(walls) if walls else 0
    print(f'processes={counted[0]} execs={counted[1]} cpu_ms={cpu:.1f} wall_ms={wall:.1f}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
