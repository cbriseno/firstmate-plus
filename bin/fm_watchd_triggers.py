"""Positive per-producer input map for the resident watcher (bin/fm-watchd.py).

This module is the single owner of what starts each watcher producer. It is
derived from bin/fm-watch.sh (the main loop, watcher_start_producers and the
stages it launches) and from bin/fm-watch-inputs.py, which already declares
the file inputs of the waits, signals and completion probes.

Each producer declares:

- launch: how the Bash watcher's own run of it is observed. ("stage", NAME)
  is the creation of state/.watch-stage-NAME.lock; ("round",) is a
  foreground phase, observed as the touch of state/.last-watcher-beat at the
  top of every round; ("marker", PATH) is a detached timer whose marker the
  loop touches right before it starts the child.
- rows: (kind, key) regular expressions of the wake-queue rows it writes.
- inputs: positive input patterns in one of three classes:
    "watched"  a path under state/ or config/;
    "external" a named path outside them (data/, FM_HOME, the Lavish state
               file), watched through its parent and filtered to the name,
               never as a recursive tree;
  An input that is not a file - herdr and tmux panes, git and gh, ssh
  remotes, pid liveness, the clock, load and a live backlog adapter - is
  "unobservable" and is covered by a deadline at today's cadence instead.
- deadlines: (marker, seconds, label). seconds may also be "heartbeat" (the
  backoff cadence), "scan-due" (due epochs inside the marker record) or
  ("aged", suffix, skip_suffix, age): marker is then a folder, and the
  deadline is due when an entry with suffix and no skip_suffix sibling turns
  age seconds old, then every age seconds while it stays. The marker is an own marker: the
  producer's action writes it, so it only seeds the deadline and never
  triggers the producer (no feedback loop). marker None means a fixed
  period, used where today's code runs the producer every round.
- own: patterns the producer's action writes. They reseed its deadlines and
  are never inputs, even when another producer's pattern would match.
- grace: seconds the Bash owner deliberately waits after an input changes
  before acting on it (the signal grace), used for coalescing and for the
  attribution window.
- level: input patterns that are pending work while they exist. The Bash
  owner consumes such a file by deleting it, and leaves it for a later round
  when the wake-queue lock is busy or an operation still holds the task's
  lock, so its presence, not only its last change, explains a later row. The
  resident retries its producer while one remains.

A path that no producer declares never triggers anything.
"""

import fnmatch
import os
import re

ROOTS = ("state", "config", "data", "home", "lavish")


def env_int(env, name, default, minimum=0):
    raw = env.get(name, "")
    if raw.isdigit() and int(raw) >= minimum:
        return int(raw)
    return default


class Producer(object):
    def __init__(self, name, launch, rows=(), inputs=(), deadlines=(), own=(),
                 grace=0, disposition="event", note="", level=()):
        self.name = name
        self.launch = tuple(launch)
        self.rows = [(re.compile(kind), re.compile(key)) for kind, key in rows]
        self.inputs = list(inputs)
        self.deadlines = list(deadlines)
        self.own = list(own)
        self.grace = grace
        self.level = list(level)
        self.disposition = disposition
        self.note = note

    def writes(self, kind, key):
        return any(k.fullmatch(kind) and r.fullmatch(key) for k, r in self.rows)


def W(root, pattern):
    return ("watched", root, pattern)


def X(root, pattern):
    return ("external", root, pattern)


def producers(env=None):
    """The producer map, with cadences read from the same variables as Bash."""
    env = os.environ if env is None else env
    poll = env_int(env, "FM_POLL", 15, 1)
    check = env_int(env, "FM_CHECK_INTERVAL", 300, 1)
    events = env_int(env, "FM_EVENTS_INTERVAL", 60, 1)
    inactive = env_int(env, "FM_INACTIVE_RECONCILE_SECS", 900, 60)
    lane = env_int(env, "FM_LANE_CAPACITY_PUBLISH_INTERVAL", 300, 0)
    summary = env_int(env, "FM_HOME_SUMMARY_INTERVAL", 300, 1)
    sample = env_int(env, "FM_DIAG_SAMPLE_SECS", 300, 1)
    secondmate = env_int(env, "FM_SECONDMATE_LIVENESS_SECS", 60, 1)
    backstop = env_int(env, "FM_CODEX_TURN_BACKSTOP_SECS", 120, 1)
    grace = env_int(env, "FM_SIGNAL_GRACE", 30, 0)
    info = max(env_int(env, "FM_INFO_SUMMARY_SECS", 3600, 0), 900)

    task_files = [W("state", "*.meta"), W("state", "*.parked")]
    return [
        Producer(
            "signals", ("round",),
            rows=[("signal", r".*"), ("check", r"status-bookkeeping"),
                  ("check", r"worker-error:.*"), ("check", r"worker-message:.*")],
            inputs=[W("state", "*.status"), W("state", "*.turn-ended")],
            own=[".seen-*", ".hb-surfaced-*", ".*.home-appends", ".*.open-decisions-cursor",
                 ".watch-scan-signals", ".watch-scan-turns", ".watch-scan-wait-signals"],
            grace=grace,
            note="process_signals, worker_wait_signal_tick, process_worker_turn_ends"),
        Producer(
            "pause-wakes", ("round",),
            rows=[("check", r"ready-work:primary:pause:.*")],
            inputs=[W("state", ".watch-pause-wake-*")],
            level=[".watch-pause-wake-*"],
            note="collect_pause_wakes; a wake waits while its pause operation holds"
                 " the task's lock"),
        Producer(
            "relay-results", ("round",),
            rows=[("check", r".*\.relay-result")],
            inputs=[W("state", "*.relay-result"), W("state", "*.relay-result.reading")],
            level=["*.relay-result", "*.relay-result.reading"],
            note="relay results read at the top of the round"),
        Producer(
            "budget-alarms", ("round",),
            rows=[("check", r"budget:.*")],
            inputs=[W("state", "*.budget-alarm")],
            level=["*.budget-alarm"],
            note="alarm files written by the detached budget check"),
        Producer(
            "heartbeat", ("round",),
            rows=[("heartbeat", r"heartbeat")],
            deadlines=[(".last-heartbeat", "heartbeat", "heartbeat")],
            own=[".last-heartbeat", ".heartbeat-streak"],
            disposition="deadline",
            note="backoff HEARTBEAT * 2^streak, capped at HEARTBEAT_MAX"),
        Producer(
            "test-run-stall", ("round",),
            rows=[("check", r"test-run-stall:.*")],
            deadlines=[(None, env_int(env, "FM_TEST_STALL_POLL_SECS", 30, 1), "poll")],
            disposition="deadline",
            note="runner processes under FM_TEST_LOCK_DIR are not state files"),
        Producer(
            "owned-wait-pages", ("round",),
            rows=[("check", r"firstmate-fault:(ready-stall|ready-work-view|resume|governor|remote-test):.*")],
            deadlines=[(None, 30, "poll")],
            own=["owned-waits/paged/*"],
            disposition="deadline",
            note="polls wait records and host admission state before queued wakes"),
        Producer(
            "procevent-surface", ("round",),
            rows=[("check", r"procevent:[^:]+:[0-9]+")],
            inputs=[W("state", "procevent-inbox/*.result"),
                    W("state", "procevent-inbox/*.handled")],
            deadlines=[("procevent-inbox", ("aged", ".result", ".handled", 300), "aged")],
            disposition="mixed",
            note="procevent_surface_queued surfaces an unhandled result once it is"
                 " 300 s old, then again every 300 s"),
        Producer(
            "info-summary", ("round",),
            rows=[("check", r"informational-summary")],
            inputs=[W("state", ".watch-info")],
            deadlines=[(".last-info-summary", info, "batch")],
            own=[".last-info-summary"],
            disposition="mixed",
            note="watch_info_summary_tick: one batch per FM_INFO_SUMMARY_SECS"),
        Producer(
            "worker-completion", ("round",),
            rows=[("check", r"worker-idle:.*"), ("check", r"worker-close:.*"),
                  ("check", r"codex-weekly-quota:.*"), ("check", r"idle-review:.*")],
            inputs=task_files + [
                W("state", "*.status"), W("state", "*.turn-ended"),
                W("state", "*.relay-ready"), W("state", "*.inbox/*"),
                W("state", "*.jobs/*"), W("state", ".pause-general"),
                W("state", ".codex-weekly-notice-park"),
                W("state", ".obligation-close-*"), W("state", ".deadline-pending-close-*")],
            # worker-inventory/<task> is read by the pass but written only by
            # its own Herdr pane review, so it can never be news to it.
            own=[".watch-scan-completion", "worker-inventory/*"],
            deadlines=[(None, poll, "unparked")],
            disposition="mixed",
            note="live workers are re-sampled every round (fm-watch-inputs.py completion)"),
        Producer(
            "ready", ("stage", "ready"),
            rows=[("check", r"autodispatch-.*"), ("check", r"spawn-deferred-.*"),
                  ("check", r"ready-work:(?!primary:pause:).*"),
                  ("check", r"obligation:ready-plan-.*"),
                  ("check", r"firstmate-fault:ready-.*")],
            inputs=task_files + [
                W("state", "*.status"), W("state", "*.spawn-deferred"),
                W("state", "lane-capacity.json"), W("state", ".pause-general"),
                W("state", ".autodispatch-failed-*"), W("state", ".spawn-retry-failure-*"),
                W("state", ".pause-resume-failed-*"), W("state", ".alignment-refused-*"),
                W("config", "auto-land"), W("config", "lane-capacity*"),
                W("config", "crew-dispatch.json"),
                X("data", "backlog.md"), X("data", "secondmates.md"),
                X("data", "*/brief.md"), X("data", "*/acceptance.json")],
            deadlines=[(".ready-observed", 300, "observed")],
            own=[".ready-observed", ".watch-ready-probe", ".watch-ready-backlog",
                 ".ready-work-wake", ".ready-stall-*", ".ready-accept-*", ".unbriefed-seen-*",
                 ".ready-work-unavailable", ".autodispatch-lock-*",
                 "owned-waits/dispatch/*", "owned-waits/dispatch-view/*"],
            note="a live backlog adapter is unobservable; the 300 s deadline covers it"),
        Producer(
            "inactive", ("stage", "inactive"),
            rows=[("check", r"cleanup-disposition:.*")],
            deadlines=[(".inactive-outcome-reconcile", inactive, "scan")],
            own=[".inactive-outcome-reconcile"],
            disposition="deadline"),
        Producer(
            "checks", ("stage", "checks"),
            rows=[("check", r"merged-.*"), ("check", r"pr-poll-retirement"),
                  ("check", r"unauthenticated-state-checks"), ("check", r".*\.check\.sh"),
                  ("check", r"check-.*")],
            inputs=[W("state", "*.check.sh")],
            deadlines=[(".last-check", check, "sweep")],
            own=[".last-check", ".watch-check-publishing"],
            disposition="deadline",
            note="git, gh and check scripts are unobservable"),
        Producer(
            "secondmates", ("stage", "secondmates"),
            rows=[("check", r"secondmate-.*")],
            inputs=[X("data", "secondmates.md")],
            deadlines=[(".secondmate-liveness-tick", secondmate, "liveness"),
                       (None, poll, "foreign-queues")],
            own=[".secondmate-liveness-tick", ".secondmate-wake-*",
                 ".secondmate-relaunch-bound-*", ".secondmate-unreachable-*"],
            disposition="round",
            note="foreign wake queues are observed every round today"),
        Producer(
            "primary", ("stage", "primary"),
            rows=[("check", r"primary-work:continue:.*"), ("check", r"hold-review.*")],
            inputs=[W("state", ".primary-turn"), W("state", ".afk"),
                    W("state", ".primary-wake-reminder")],
            deadlines=[(None, poll, "active-turn")],
            own=[".primary-wake-attempt", ".primary-wake-batch"],
            disposition="round",
            note="the active-turn tick compares the clock with the primary turn"),
        Producer(
            "events", ("stage", "events"),
            rows=[("check", r"procevent:lavish-watch:.*"), ("check", r"procevent:reconcile:.*"),
                  ("check", r"procevent:[^:]+:unattended:.*"),
                  ("check", r"procevent:[^:]+:(stranded|launch-failed).*")],
            inputs=[W("state", "procevent/*.source"), X("home", ".lavish"),
                    X("home", ".lavish/*"), X("lavish", "state.json")],
            deadlines=[(".events-scanned", events, "scan")],
            own=[".events-scanned", ".lavish-watch-error", ".procevent-reconcile-failures"]),
        Producer(
            "obligations", ("stage", "obligations"),
            rows=[("check", r"obligation:.*"), ("check", r"primary-action:.*"),
                  ("check", r"firstmate-fault:primary-action-queue"),
                  ("check", r"firstmate-fault:parked-orphan-.*"),
                  ("check", r"dependency-delivery:.*")],
            inputs=task_files + [
                W("state", "*.status"), W("state", "*.jobs"),
                W("state", "primary-actions/*"), W("state", "primary-actions/*/*"),
                W("state", ".obligation-action-*"), W("state", ".pause-general"),
                W("config", "obligation-seconds"), W("config", "obligation-max-seconds"),
                X("data", ".delegations")],
            deadlines=[(".watch-scan-waits", "scan-due", "waits"),
                       (".worker-obligations-scan", check, "status"),
                       (None, poll, "unreused")],
            own=[".watch-scan-waits", ".watch-scan-actions", ".worker-obligations-scan",
                 ".obligation-*", ".parked-orphan-*", ".pause-notice-*", ".pause-retries-*",
                 ".pause-legacy-checked-*", ".primary-action-code-red",
                 ".watch-dependency-remote"],
            disposition="mixed",
            note="a task without a reusable scan row is re-evaluated every round"),
        Producer(
            "dependencies", ("stage", "dependencies"),
            rows=[("check", r"dependency-delivery:.*")],
            deadlines=[(".watch-dependency-remote", 15, "remote")],
            own=[".watch-dependency-remote"],
            disposition="deadline",
            note="remote dependency waits are unobservable"),
        Producer(
            "panes", ("stage", "panes"),
            rows=[("stale", r".*"), ("check", r"native-transition:.*"),
                  ("check", r"worker-relaunch-.*"), ("check", r"login-expiry.*"),
                  ("check", r"firstmate-fault:wedge.*"), ("check", r"[A-Za-z0-9_-]+:w[0-9A-Za-z]+(:p[0-9]+)?|%[0-9]+|[A-Za-z0-9_-]+:[0-9]+(\.[0-9]+)?")],
            deadlines=[(".pane-observed", 300, "panes")],
            own=[".pane-observed", ".wedge-*", ".stale-*", ".pane-hash-*", ".hb-*"],
            disposition="deadline",
            note="herdr and tmux panes are unobservable"),
        Producer(
            "maintenance", ("stage", "maintenance"),
            rows=[("check", r"disk-low")],
            inputs=[W("config", "herdr-project-groups"), W("config", "fleet-ledger"),
                    W("state", ".fleet-ledger-spool/*"), W("state", ".fleet-liveness/*.json")],
            deadlines=[(".cleanup-probed", 60, "cleanup")],
            own=[".cleanup-probed", ".fleet-ledger-captured"],
            disposition="deadline",
            note="worktrees and disk space are unobservable"),
        Producer(
            "task-jobs", ("round",),
            inputs=[W("state", "*.jobs/*")],
            note="fm-task-job.py --dispatch; it writes no row itself"),
        Producer(
            "relay-dispatch", ("round",),
            inputs=[W("state", "*.relay-ready"), W("state", "*.relay-request"),
                    W("state", "relay/*")],
            note="fm-worker-relay.py --dispatch; it writes no row itself"),
        Producer(
            "reconcile-requests", ("round",),
            inputs=[W("state", "reconcile-notify/request-*.json"),
                    W("state", "reconcile-notify/.processing-request-*.json")],
            level=["reconcile-notify/request-*.json",
                   "reconcile-notify/.processing-request-*.json"]),
        Producer(
            "budgets", ("marker", ".budgets-tick"),
            deadlines=[(".budgets-tick", sample, "tick")],
            own=[".budgets-tick"], disposition="deadline"),
        Producer(
            "worker-sample", ("marker", ".diag-worker-sample"),
            deadlines=[(".diag-worker-sample", sample, "sample")],
            own=[".diag-worker-sample"], disposition="deadline"),
        Producer(
            "home-summary", ("marker", ".home-summary-attempt"),
            inputs=[W("state", ".home-summary-request")], level=[".home-summary-request"],
            deadlines=[("home-summary.json", summary, "summary")],
            own=[".home-summary-attempt", "home-summary.json"], disposition="deadline"),
        Producer(
            "lane-capacity", ("marker", "lane-capacity.json"),
            deadlines=[("lane-capacity.json", lane, "publish")],
            own=["lane-capacity.json"], disposition="deadline"),
        Producer(
            "codex-turn-backstop", ("marker", ".codex-turn-backstop"),
            rows=[("check", r"worker-turn-failure:.*")],
            deadlines=[(".codex-turn-backstop", backstop, "backstop")],
            own=[".codex-turn-backstop"], disposition="deadline"),
    ]


# Rows that tools outside the watcher write directly: worker status
# commands, primary actions, mail, inbox, process-event runners and the
# others listed by grep for fm_wake_append. They are queue inputs for
# delivery (stage 4), not producer outputs, so they carry no coverage duty
# when they appear outside a watcher run.
EXTERNAL_ROWS = [
    ("signal", r".*\.status"),
    ("check", r"primary-action(-orphan)?:.*"),
    ("check", r"procevent:.*"),
    ("check", r"dependency-delivery:.*"),
    ("check", r"captain-answer:.*"),
    ("check", r"inbox:.*"),
    ("check", r"mail:.*"),
    ("check", r"contribution-.*"),
    ("check", r"extensions-runtime-drift:.*"),
    ("check", r"primary-relay-auto:.*"),
    ("check", r"supervision-host-return:.*"),
    ("check", r"autodispatch-failed-.*"),
    ("check", r"codex-native"),
    ("check", r"startup-network"),
    ("check", r"merged-.*"),
    ("check", r"obligation:.*"),
    ("check", r"cleanup-disposition:.*"),
    ("check", r"primary-work:continue:.*"),
    ("check", r"child-outcome-.*"),
]
_EXTERNAL = [(re.compile(k), re.compile(v)) for k, v in EXTERNAL_ROWS]


def external_writer(kind, key):
    return any(k.fullmatch(kind) and v.fullmatch(key) for k, v in _EXTERNAL)


def match(pattern, rel):
    """Segment-wise glob: '*' never crosses '/'."""
    parts = rel.split("/")
    want = pattern.split("/")
    if len(parts) != len(want):
        return False
    return all(fnmatch.fnmatchcase(p, w) for p, w in zip(parts, want))


class Map(object):
    """The compiled map: classification of paths and rows."""

    def __init__(self, plist):
        self.producers = plist
        self.by_name = dict((p.name, p) for p in plist)
        self.stage_launch = {}
        self.marker_launch = {}
        self.round = []
        for p in plist:
            if p.launch[0] == "stage":
                self.stage_launch.setdefault(p.launch[1], []).append(p)
            elif p.launch[0] == "marker":
                self.marker_launch.setdefault(p.launch[1], []).append(p)
            else:
                self.round.append(p)

    def owners(self, root, rel):
        if root != "state":
            return []
        return [p for p in self.producers if any(match(o, rel) for o in p.own)]

    def triggered(self, root, rel):
        """Producers whose positive inputs include this path.

        A producer's own markers never trigger it, even when one of its
        input patterns matches; another producer may still read them.
        """
        found = []
        for p in self.producers:
            if root == "state" and any(match(o, rel) for o in p.own):
                continue
            for _cls, iroot, pattern in p.inputs:
                if iroot == root and match(pattern, rel):
                    found.append(p)
                    break
        return found

    def writers(self, kind, key):
        return [p for p in self.producers if p.writes(kind, key)]

    def input_patterns(self):
        """{root: set(pattern)} of every input, own marker and launch path."""
        patterns = dict((root, set()) for root in ROOTS)
        for p in self.producers:
            for _cls, root, pattern in p.inputs:
                patterns[root].add(pattern)
            for own in p.own:
                patterns["state"].add(own)
            for marker, _seconds, _label in p.deadlines:
                if marker:
                    patterns["state"].add(marker)
            if p.launch[0] == "marker":
                patterns["state"].add(p.launch[1])
        patterns["state"].update([".watch-stage-*.lock", ".last-watcher-beat",
                                  ".wake-queue", ".watch-deliveries.log"])
        return patterns


HOT = ("*.status", ".wake-queue", ".watch-deliveries.log", ".last-watcher-beat")


def any_glob(patterns):
    """One compiled matcher for a set of globs: name -> bool.

    A directory is listed against every declared pattern on each scan, so the
    patterns are joined into a single regular expression once instead of
    calling fnmatch per pattern per name.
    """
    patterns = sorted(set(patterns))
    if not patterns:
        return lambda name: False
    rx = re.compile("|".join("(?:%s)" % fnmatch.translate(p) for p in patterns))
    return lambda name: rx.match(name) is not None


def dir_specs(roots, patterns, DirSpec):
    """DirSpec list for {root: path} from {root: patterns}; nested by segment."""
    compiled = {}

    def matchers(pats, hot):
        key = (tuple(sorted(pats)), tuple(hot))
        if key not in compiled:
            nested = {}
            for p in pats:
                if "/" in p:
                    head, rest = p.split("/", 1)
                    nested.setdefault(head, []).append(rest)
            heads = [(any_glob([head]), tuple(sorted(rests)))
                     for head, rests in sorted(nested.items())]
            compiled[key] = (any_glob([p for p in pats if "/" not in p]), any_glob(hot),
                             any_glob(list(nested)), heads)
        return compiled[key]

    def build(path, pats, hot):
        interest, hot_name, any_head, heads = matchers(pats, hot)
        literals = None
        if not heads and not any(c in p for p in pats for c in "*?["):
            literals = sorted(pats)

        def child(name):
            if not any_head(name):
                return None
            subs = []
            for head, rests in heads:
                if head(name):
                    subs.extend(rests)
            return build(os.path.join(path, name), subs, ()) if subs else None

        return DirSpec(path, interest, hot_name, child, literals)

    specs = []
    for root, path in roots.items():
        pats = sorted(patterns.get(root, ()))
        if not pats or not path:
            continue
        specs.append(build(path, pats, HOT if root == "state" else ()))
    return specs
