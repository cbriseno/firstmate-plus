#!/usr/bin/env python3
"""Firstmate's machine-wide resource governor (library: fm_governor.py).

  fm-governor.py profile
      Print the effective usage profile and where it comes from.
  fm-governor.py lint-memory-kib
      Print memory available above the owner's reserve, in KiB, after the
      linter acquires the host lock. Print nothing when off or unmeasured.
  fm-governor.py park-recheck-slots
      Bound concurrent rechecks of older park receipts under the host policy.
  fm-governor.py status [--json]
      Hardware, the profile's policy, the live sample, contention level,
      learned costs, every governed unit and whether a test would start now.
  fm-governor.py run KIND [--owner TASK] -- COMMAND...
      Queue COMMAND as one heavy unit (test, lint, lab, job), run it at the
      profile's low priority once admitted, and return its exit status.
      Passes straight through when the governor is off.
  fm-governor.py admit KIND [--owner TASK] [--footprint-gb GIB] [--json]
      One-shot admission for an agent session (session) or a relay or
      relaunch of a live agent (replacement).  Exit 0 admits and reserves the
      place for a few minutes; exit 75 defers with the reason on stdout.
  fm-governor.py tick
      Try one control pass or return the installed controller's latest state.
  fm-governor.py load-ceiling
      Print the runnable-task count (cores x the profile's high contention
      line) a load wait must stay at or above; exit 1 when off.
  fm-governor.py nest
      Run in the background by a wrapper inside a governed unit that only
      waits on the remote test host: counts the wrapper as that unit's nested
      waiting child until it exits, so the unit holds no heavy slot meanwhile.
  fm-governor.py bind-installed HOME
      Bind the shared pool to this installation at bootstrap.

Exit 64 means a usage error, including an unknown usage profile.
"""
import argparse
import json
import os
from pathlib import Path
import sys

import fm_governor


def main():
    entry = Path(__file__).resolve()
    try:
        if (sys.argv[1:2] not in (["bind-installed"], ["lint-memory-kib"])
                and os.environ.get("FM_USAGE_PROFILE") != "off"):
            installed = fm_governor.installed_cli()
            if installed is not None and installed.resolve() != entry:
                os.execv(sys.executable, [sys.executable, "-B", str(installed), *sys.argv[1:]])
    except (OSError, ValueError) as error:
        print(f"firstmate governor: {error}", file=sys.stderr)
        return 125
    parser = argparse.ArgumentParser(description="Firstmate resource governor")
    commands = parser.add_subparsers(dest="action", required=True)
    commands.add_parser("profile")
    show = commands.add_parser("status")
    show.add_argument("--json", action="store_true")
    execute = commands.add_parser("run")
    execute.add_argument("kind", choices=fm_governor.HEAVY + ("session",))
    execute.add_argument("--owner")
    gate = commands.add_parser("admit")
    gate.add_argument("kind", choices=("session", "replacement"))
    gate.add_argument("--owner")
    gate.add_argument("--footprint-gb", type=float)
    gate.add_argument("--no-reserve", action="store_true")
    gate.add_argument("--json", action="store_true")
    commands.add_parser("lint-memory-kib")
    commands.add_parser("park-recheck-slots")
    commands.add_parser("tick")
    commands.add_parser("load-ceiling")
    commands.add_parser("nest")
    commands.add_parser("bind-installed").add_argument("home", type=Path)
    # The command after "--" is split off before parsing: an argparse
    # remainder after KIND would swallow "--owner" as part of the command.
    argv = sys.argv[1:]
    command = []
    if argv[:1] == ["run"] and "--" in argv:
        split = argv.index("--")
        argv, command = argv[:split], argv[split + 1:]
    args = parser.parse_args(argv)
    if args.action == "bind-installed":
        try:
            fm_governor.bind_installed(entry, args.home)
        except (OSError, ValueError) as error:
            print(f"firstmate governor: {error}", file=sys.stderr)
            return 125
        return 0
    try:
        profile, source = fm_governor.profile_source()
    except ValueError as error:
        print(f"firstmate governor: {error}", file=sys.stderr)
        return 64
    if args.action == "nest":
        # A background helper must not hold its caller's pipes open.
        os.closerange(3, 256)
        return fm_governor.nest()
    if args.action == "profile":
        print(f"{profile or 'off'} {source}")
        return 0
    if args.action == "run":
        if not command:
            execute.error("missing command after --")
        try:
            return fm_governor.run(args.kind, command, owner=args.owner)
        except OSError as error:
            print(f"firstmate governor: {error}", file=sys.stderr)
            return 125
    if args.action == "admit":
        ok, reason, numbers = fm_governor.admit(args.kind, owner=args.owner, footprint_gib=args.footprint_gb,
                                                reserve=not args.no_reserve)
        if args.json:
            print(json.dumps({"admit": ok, "reason": reason, **numbers}, sort_keys=True))
        else:
            print(("admit " if ok else "defer ") + reason)
        return 0 if ok else 75
    if args.action == "park-recheck-slots":
        hw = fm_governor.hardware_cached()
        sample = fm_governor.fixture().get("sample") or fm_governor.raw_sample({})
        print(fm_governor.park_recheck_slots(profile, hw, sample))
        return 0
    if args.action == "lint-memory-kib":
        if profile is not None:
            hw = fm_governor.hardware_cached()
            fixture = fm_governor.fixture().get("sample", {})
            available = (fixture or fm_governor.raw_sample({})).get("available")
            # A host without a memory probe reports zero. Retain the physical
            # ceiling there. A fixture can explicitly exercise zero free memory.
            if available or "available" in fixture:
                reserve = fm_governor.policy(profile, hw)["keep_memory"]
                print(max(0, int((available - reserve) // 1024)))
        return 0
    if args.action == "load-ceiling":
        if profile is None:
            return 1
        pol = fm_governor.policy(profile, fm_governor.hardware_cached())
        print(f"{pol['cores'] * pol['tolerance'][0]:g}")
        return 0
    if args.action == "tick":
        if profile is not None:
            print(json.dumps(fm_governor.tick(profile), sort_keys=True))
        return 0
    report = fm_governor.status()
    if args.json:
        print(json.dumps(report, sort_keys=True, default=str))
        return 0
    print(f"profile: {report['profile']} ({report['source']})")
    if profile is None:
        print("governor off: the legacy lane thresholds decide")
        return 0
    hw, pol, sample = report["hardware"], report["policy"], report["sample"] or {}
    split = ""
    if hw.get("performance_cores"):
        split = f" ({hw['performance_cores']}P+{hw.get('efficiency_cores') or 0}E)"
    print(f"hardware: {hw['cores']:g} cores{split}, {hw['memory'] / fm_governor.GIB:.1f} GiB memory, "
          f"{hw.get('swap', 0) / fm_governor.GIB:.1f} GiB swap")
    print(f"owner keeps: {pol['headroom_cores']:.2f} cores idle, {pol['keep_memory'] / fm_governor.GIB:.1f} GiB "
          f"available; contention high/critical at {pol['tolerance'][0]:g}/{pol['tolerance'][1]:g} runnable per core")
    print(f"live: {sample.get('busy', 0):.2f} cores busy, {sample.get('pool', 0):.2f} governed, "
          f"{sample.get('outside', 0):.2f} outside (held), {sample.get('runnable_smooth', 0):.1f} runnable, "
          f"{sample.get('available', 0) / fm_governor.GIB:.1f} GiB available; level {report['level']}")
    for unit in report["units"]:
        flags = " paused" if unit.get("paused") else ""
        flags += " lowered" if unit.get("lowered") else ""
        flags += " idle" if unit.get("idle") else ""
        print(f"unit: {unit['kind']} {unit['state']}{flags} owner={unit['owner'] or '-'} id={unit['id']}")
    nxt = report["next_test"]
    print(f"next test: {'admit' if nxt['admit'] else 'wait'} ({nxt['reason']}); CPU budget "
          f"{nxt['cpu_budget']:g}, committed {nxt['committed_cpu']:g}, memory room {nxt['memory_room_gib']:g} GiB")
    print("This forecast covers local suites and local retries only. "
          "The remote host decides when a remote suite can run.")
    if report.get("last_action"):
        print(f"last action: {report['last_action']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
