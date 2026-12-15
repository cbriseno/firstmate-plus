#!/usr/bin/env python3
"""fm-pilot.py - the model-chain A/B pilot: provider tiers, arms, the per-unit
ledger, scoped escalation, reviewer choice and the pace governor.

Usage:
  fm-pilot.py matrix [--arm control|treatment]
  fm-pilot.py assign UNIT [--arm control|treatment|auto] [--work plan|self-repair]
  fm-pilot.py arm-of UNIT
  fm-pilot.py check-unit BRIEF
  fm-pilot.py record-launch UNIT --harness H --model M --effort E [--category C]
                            [--pace VERDICT] [--relaunch | --launch-kind fresh|relaunch]
  fm-pilot.py escalate UNIT --failure-log FILE --tried TEXT
  fm-pilot.py reviewer UNIT
  fm-pilot.py review UNIT --round N --harness H --model M --verdict approve|changes
                     [--review-task ID] [--findings N] [--confirmed N]
                     [--single-source N] [--single-source-tested N]
  fm-pilot.py event UNIT accept|rework|defect [--reason TEXT]
  fm-pilot.py pace --provider P [--arm A] [--work plan|self-repair] [--effort E]
                   [--snapshot FILE] [--unit UNIT]
  fm-pilot.py report [--json]

This file is the single owner of the pilot contract; docs/configuration.md
"Model-chain pilot" describes the configuration for operators and the
model-chain-pilot skill owns when firstmate runs each command.

Configuration lives in config/crew-dispatch.json (FM_CONFIG_OVERRIDE or
$FM_HOME/config) as three optional keys beside rules and default:
  providers  enabled worker providers in preference order; defaults to the
             order of the tiers table.
  tiers      {provider: {strong|medium|cheap: profile}}; a use or default entry
             {"tier": T, ...} expands to that tier's profile for every enabled
             provider, its other fields overriding the tier's, plus provider.
  pilot      {"treatment": {"rules": [...], "default": ...},
              "budgets": {provider: {"floor_percent": N,
                          "credits": {"start": N, "cap": N, "until": ISO,
                                      "arms": [arm...]}}},
              "review": {"tier_by_class": {class: tier}, "default_tier": T}}
A matrix without these keys is returned byte-for-byte by `matrix`, so existing
installations dispatch exactly as before. The treatment arm replaces the
control rule of the same category and adds new categories such as scoped.

The ledger is data/pilot/units.jsonl (FM_DATA_OVERRIDE or $FM_HOME/data), one
JSON event per line; meter readings the governor takes go to
data/pilot/meter.jsonl. Per-unit usage comes from data/<unit>/usage.json
(bin/fm_task_usage.py) of the unit and of its linked review tasks.
Report USD is a list-price estimate. Comparisons require complete prices for
all accepted units. Client credit estimates show separate session coverage.

Arms alternate per unit: the arm with fewer units, ties broken against the
last assigned arm, the first unit in control. A unit keeps its first arm.

Scoped chain: the launch profile, then one retry on the same model one effort
step higher (capped at the harness ceiling), then the strong tier of the same
provider; each step is a fresh session (fm-control.sh relaunch) seeded only
with the escalation note this command writes, never the old transcript.

Reviewer: a model other than the author's last; from another provider when
two or more providers are enabled; tier from pilot.review.tier_by_class
(default scoped=medium, anything else strong). Review rounds are capped at 2.

Pace governor, per provider, from the real meter (quota-axi --json): with a
weekly allowance above the floor, the daily budget is (percent remaining -
floor) / days to the weekly reset; at or below the floor, a credits budget
(start - cap reserve kept) pays only its listed arms until `until`. Spend today
is measured from the first meter reading of the current reset-anchored day.
Verdicts: launch (within pace); lower-effort (over pace: one effort step down,
plan and self-repair alike); defer-self-repair (well over pace or effort
already lowest: plan units launch lowered, self-repair waits); stop (no
budget, floor reached, or credits not payable for this arm). An unknown meter
is neutral (launch). The governor gates only fresh launches; a relaunch or
escalation of a running unit is never cut.
Exit codes: 0 ok; 2 usage or configuration error; 3 nothing further (chain
exhausted, review round limit); 75 pace deferral (pace verdict defer or stop).
"""
import argparse
import datetime as dt
import json
import math
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ARMS = ('control', 'treatment')
TIERS = ('strong', 'medium', 'cheap')
EFFORTS = ('low', 'medium', 'high', 'xhigh', 'max')
HARNESS_MAX_EFFORT = {'codex': 'xhigh', 'claude': 'max'}
HARNESS_PROVIDER = {'codex': 'codex', 'claude': 'claude'}
PILOT_KEYS = ('providers', 'tiers', 'pilot')
SCOPED_HEADINGS = ('## Failing tests', '## Files', '## Done criterion')
DEFAULT_REVIEW_TIERS = {'scoped': 'medium'}
FAILURE_TAIL_LINES = 80


class PilotError(Exception):
    pass


def home():
    root = Path(__file__).resolve().parent.parent
    return Path(os.environ.get('FM_HOME') or root)


def config_dir():
    return Path(os.environ.get('FM_CONFIG_OVERRIDE') or home() / 'config')


def data_dir():
    return Path(os.environ.get('FM_DATA_OVERRIDE') or home() / 'data')


def pilot_dir():
    return data_dir() / 'pilot'


def now_utc():
    fixed = os.environ.get('FM_PILOT_NOW')
    if fixed:
        return parse_time(fixed)
    return dt.datetime.now(dt.timezone.utc)


def parse_time(text):
    value = dt.datetime.fromisoformat(str(text).replace('Z', '+00:00'))
    if value.tzinfo is None:
        value = value.replace(tzinfo=dt.timezone.utc)
    return value


def iso(value):
    return value.astimezone(dt.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def matrix_path():
    return config_dir() / 'crew-dispatch.json'


def load_matrix():
    path = matrix_path()
    try:
        text = path.read_text()
    except OSError as exc:
        raise PilotError(f'cannot read {path}: {exc.strerror}')
    try:
        doc = json.loads(text)
    except ValueError:
        raise PilotError(f'{path} is not valid JSON')
    if not isinstance(doc, dict):
        raise PilotError('top-level value must be an object')
    return text, doc


def enabled_providers(doc):
    tiers = doc.get('tiers') or {}
    if not isinstance(tiers, dict):
        raise PilotError('tiers must be an object of provider tables')
    providers = doc.get('providers', list(tiers))
    if not isinstance(providers, list) or not all(isinstance(p, str) and p for p in providers):
        raise PilotError('providers must be a list of provider names')
    if len(set(providers)) != len(providers):
        raise PilotError('providers must not repeat')
    for provider in providers:
        table = tiers.get(provider)
        if tiers and not isinstance(table, dict):
            raise PilotError(f'provider {provider} has no tiers table')
    for provider, table in tiers.items():
        if not isinstance(table, dict):
            raise PilotError(f'tiers.{provider} must be an object')
        for name, profile in table.items():
            if name not in TIERS:
                raise PilotError(f'tiers.{provider}.{name}: tier must be one of {", ".join(TIERS)}')
            if not isinstance(profile, dict) or not isinstance(profile.get('harness'), str):
                raise PilotError(f'tiers.{provider}.{name} needs a profile with harness')
    return providers


def expand_entry(entry, doc, providers):
    if not (isinstance(entry, dict) and 'tier' in entry):
        return [entry]
    tier = entry['tier']
    if tier not in TIERS:
        raise PilotError(f'unknown tier {tier!r}; use one of {", ".join(TIERS)}')
    extra = {k: v for k, v in entry.items() if k != 'tier'}
    out = []
    for provider in providers:
        profile = ((doc.get('tiers') or {}).get(provider) or {}).get(tier)
        if profile is None:
            continue
        merged = dict(profile)
        merged.update(extra)
        merged['provider'] = provider
        merged['tier'] = tier
        out.append(merged)
    if not out:
        raise PilotError(f'tier {tier!r} has no profile for the enabled providers {providers}')
    return out


def expand_use(use, doc, providers):
    single = not isinstance(use, list)
    items = [use] if single else use
    out = []
    for item in items:
        out.extend(expand_entry(item, doc, providers))
    if single and len(out) == 1:
        return out[0]
    return out


def effective_matrix(doc, arm):
    if arm not in ('', *ARMS):
        raise PilotError(f'unknown arm {arm!r}; use control or treatment')
    providers = enabled_providers(doc)
    pilot = doc.get('pilot') or {}
    if not isinstance(pilot, dict):
        raise PilotError('pilot must be an object')
    rules = list(doc.get('rules') or [])
    default = doc.get('default')
    if arm == 'treatment':
        treatment = pilot.get('treatment')
        if not isinstance(treatment, dict):
            raise PilotError('the treatment arm needs pilot.treatment with rules')
        overlay = treatment.get('rules') or []
        if not isinstance(overlay, list) or not all(isinstance(r, dict) and r.get('category') for r in overlay):
            raise PilotError('each pilot.treatment rule needs a category')
        replaced = {r['category'] for r in overlay}
        rules = [r for r in rules if r.get('category') not in replaced] + overlay
        if 'default' in treatment:
            default = treatment['default']
    out = {k: v for k, v in doc.items() if k not in PILOT_KEYS and k not in ('rules', 'default')}
    out['rules'] = []
    for rule in rules:
        if isinstance(rule, dict) and 'use' in rule:
            rule = dict(rule)
            rule['use'] = expand_use(rule['use'], doc, providers)
        out['rules'].append(rule)
    if default is not None:
        out['default'] = expand_use(default, doc, providers)
    return out


def has_pilot_keys(doc):
    return any(k in doc for k in PILOT_KEYS)


# ---- ledger -----------------------------------------------------------------

def ledger_path():
    return pilot_dir() / 'units.jsonl'


def read_jsonl(path):
    events = []
    try:
        with open(path) as handle:
            for line in handle:
                line = line.strip()
                if not line:
                    continue
                try:
                    events.append(json.loads(line))
                except ValueError:
                    continue
    except OSError:
        pass
    return events


def append_jsonl(path, record):
    path.parent.mkdir(parents=True, exist_ok=True)
    line = json.dumps(record, sort_keys=True) + '\n'
    fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o644)
    try:
        os.write(fd, line.encode())
    finally:
        os.close(fd)


def record(unit, event, **fields):
    entry = {'at': iso(now_utc()), 'unit': unit, 'event': event}
    entry.update({k: v for k, v in fields.items() if v is not None})
    append_jsonl(ledger_path(), entry)
    return entry


def unit_events(unit, events=None):
    events = read_jsonl(ledger_path()) if events is None else events
    return [e for e in events if e.get('unit') == unit]


def assigned_arm(unit, events=None):
    for event in unit_events(unit, events):
        if event.get('event') == 'assign':
            return event.get('arm')
    return None


def valid_unit(unit):
    if not re.match(r'^[A-Za-z0-9_][A-Za-z0-9._-]*$', unit or ''):
        raise PilotError(f'invalid unit id {unit!r}')
    return unit


def next_arm(events):
    counts = {arm: 0 for arm in ARMS}
    last = None
    seen = set()
    for event in events:
        if event.get('event') == 'assign' and event.get('unit') not in seen:
            seen.add(event.get('unit'))
            if event.get('arm') in counts:
                counts[event['arm']] += 1
                last = event['arm']
    if counts['control'] != counts['treatment']:
        return min(ARMS, key=lambda a: counts[a])
    if last is None:
        return 'control'
    return 'treatment' if last == 'control' else 'control'


# ---- profiles ---------------------------------------------------------------

def provider_of(profile):
    return profile.get('provider') or HARNESS_PROVIDER.get(profile.get('harness'), profile.get('harness'))


def effort_step(effort, harness, delta):
    if effort not in EFFORTS:
        return None
    ceiling = EFFORTS.index(HARNESS_MAX_EFFORT.get(harness, 'max'))
    index = EFFORTS.index(effort) + delta
    if index < 0 or index > ceiling:
        return None
    return EFFORTS[index]


def launches(unit, events=None):
    return [e for e in unit_events(unit, events) if e.get('event') == 'launch']


def tier_profile(doc, provider, tier):
    profile = ((doc.get('tiers') or {}).get(provider) or {}).get(tier)
    if profile is None:
        return None
    out = dict(profile)
    out['provider'] = provider
    out['tier'] = tier
    return out


def profile_line(profile):
    parts = [f"--harness {profile['harness']}"]
    if profile.get('model'):
        parts.append(f"--model {profile['model']}")
    if profile.get('effort'):
        parts.append(f"--effort {profile['effort']}")
    return ' '.join(parts)


# ---- commands ---------------------------------------------------------------

def cmd_matrix(args):
    text, doc = load_matrix()
    if not has_pilot_keys(doc) and args.arm in ('', 'control'):
        sys.stdout.write(text)
        return 0
    json.dump(effective_matrix(doc, args.arm), sys.stdout, indent=1)
    sys.stdout.write('\n')
    return 0


def cmd_assign(args):
    unit = valid_unit(args.unit)
    _, doc = load_matrix()
    if not isinstance(doc.get('pilot'), dict):
        raise PilotError('no pilot block in config/crew-dispatch.json; arms are off')
    events = read_jsonl(ledger_path())
    existing = assigned_arm(unit, events)
    if existing:
        if args.arm not in ('auto', existing):
            raise PilotError(f'unit {unit} is already in the {existing} arm')
        print(existing)
        return 0
    arm = next_arm(events) if args.arm == 'auto' else args.arm
    effective_matrix(doc, arm)
    record(unit, 'assign', arm=arm, work=args.work, how=('alternation' if args.arm == 'auto' else 'explicit'))
    print(arm)
    return 0


def cmd_arm_of(args):
    arm = assigned_arm(valid_unit(args.unit))
    if not arm:
        return 1
    print(arm)
    return 0


def cmd_check_unit(args):
    try:
        lines = Path(args.brief).read_text().splitlines()
    except OSError as exc:
        raise PilotError(f'cannot read {args.brief}: {exc.strerror}')
    missing = []
    for heading in SCOPED_HEADINGS:
        try:
            start = lines.index(heading)
        except ValueError:
            missing.append(heading)
            continue
        body = []
        for line in lines[start + 1:]:
            if line.startswith('#'):
                break
            if line.strip() and not re.match(r'^\s*\{[A-Z_]+\}\s*$', line):
                body.append(line)
        if not body:
            missing.append(heading + ' (empty or a placeholder)')
    if missing:
        print('scoped unit brief lacks: ' + '; '.join(missing), file=sys.stderr)
        return 1
    return 0


def cmd_record_launch(args):
    unit = valid_unit(args.unit)
    arm = assigned_arm(unit)
    if not arm:
        return 0
    provider = args.provider or HARNESS_PROVIDER.get(args.harness, args.harness)
    record(unit, 'launch', arm=arm, harness=args.harness, provider=provider, model=args.model,
           effort=args.effort, category=args.category or None,
           relaunch=bool(args.relaunch or args.launch_kind == 'relaunch'),
           pace=args.pace or None)
    return 0


def cmd_escalate(args):
    unit = valid_unit(args.unit)
    _, doc = load_matrix()
    events = read_jsonl(ledger_path())
    runs = launches(unit, events)
    if not runs:
        raise PilotError(f'unit {unit} has no recorded launch to escalate from')
    first, last = runs[0], runs[-1]
    escalations = [e for e in unit_events(unit, events) if e.get('event') == 'escalate']
    step = len(escalations) + 1
    target = None
    if step == 1:
        effort = effort_step(last.get('effort'), last.get('harness'), 1)
        if effort:
            target = {'harness': last['harness'], 'model': last.get('model'), 'effort': effort,
                      'provider': last.get('provider'), 'kind': 'retry-higher-effort'}
        else:
            step = 2
    if step == 2:
        strong = tier_profile(doc, first.get('provider') or provider_of(first), 'strong')
        if strong and (strong.get('model'), strong.get('effort')) != (last.get('model'), last.get('effort')):
            target = dict(strong)
            target['kind'] = 'strong-tier'
    if target is None:
        print(f'escalation chain exhausted for {unit}; report it to firstmate', file=sys.stderr)
        return 3
    try:
        log_lines = Path(args.failure_log).read_text(errors='replace').splitlines()
    except OSError as exc:
        raise PilotError(f'cannot read {args.failure_log}: {exc.strerror}')
    tried = ' '.join(args.tried.split())
    brief = data_dir() / unit / 'brief.md'
    note = data_dir() / unit / f'escalation-{step}.md'
    files = []
    try:
        lines = brief.read_text().splitlines()
        if '## Files' in lines:
            for line in lines[lines.index('## Files') + 1:]:
                if line.startswith('#'):
                    break
                if line.strip():
                    files.append(line)
    except OSError:
        pass
    body = [
        f'# Escalation {step} for {unit}',
        '',
        f'Start from the original brief: {brief}',
        'This is a fresh session: do not look for or resume the previous transcript.',
        '',
        '## Files',
        *(files or ['(see the brief)']),
        '',
        '## Tried',
        tried,
        '',
        f'## Last {FAILURE_TAIL_LINES} lines of the failure',
        '```',
        *log_lines[-FAILURE_TAIL_LINES:],
        '```',
    ]
    note.parent.mkdir(parents=True, exist_ok=True)
    note.write_text('\n'.join(body) + '\n')
    record(unit, 'escalate', step=step, kind=target['kind'], harness=target['harness'],
           model=target.get('model'), effort=target.get('effort'), note=str(note))
    print(f'next: {profile_line(target)}')
    print(f'note: {note}')
    print(f'relaunch: bin/fm-control.sh {unit} relaunch {profile_line(target)} --note-file {note}')
    return 0


def choose_reviewer(doc, arm, author, category):
    providers = enabled_providers(doc) or [provider_of(author)]
    review = (doc.get('pilot') or {}).get('review') or {}
    tier_map = dict(DEFAULT_REVIEW_TIERS)
    tier_map.update(review.get('tier_by_class') or {})
    tier = tier_map.get(category, review.get('default_tier', 'strong'))
    author_provider = provider_of(author)
    others = [p for p in providers if p != author_provider]
    order = [tier] + [t for t in ('strong', 'medium', 'cheap') if t != tier]
    pools = others if others else [author_provider]
    for provider in pools:
        for name in order:
            profile = tier_profile(doc, provider, name)
            if profile and profile.get('model') != author.get('model'):
                return profile
    return None


def cmd_reviewer(args):
    unit = valid_unit(args.unit)
    _, doc = load_matrix()
    runs = launches(unit)
    if not runs:
        raise PilotError(f'unit {unit} has no recorded launch, so its author is unknown')
    author = runs[-1]
    profile = choose_reviewer(doc, author.get('arm'), author, author.get('category'))
    if profile is None:
        raise PilotError('no enabled tier offers a model other than the author\'s')
    print(f'reviewer: {profile_line(profile)} provider={profile["provider"]} tier={profile["tier"]}')
    print('session: fresh; at most 2 rounds; verify each single-source finding with a test')
    return 0


def cmd_review(args):
    unit = valid_unit(args.unit)
    _, doc = load_matrix()
    events = read_jsonl(ledger_path())
    runs = launches(unit, events)
    if not runs:
        raise PilotError(f'unit {unit} has no recorded launch, so its author is unknown')
    author = runs[-1]
    if args.round not in (1, 2):
        print('review rounds are capped at 2', file=sys.stderr)
        return 3
    if args.model == author.get('model'):
        raise PilotError('the reviewer must be a different model than the author')
    providers = enabled_providers(doc)
    reviewer_provider = HARNESS_PROVIDER.get(args.harness, args.harness)
    if len(providers) >= 2 and reviewer_provider == provider_of(author):
        raise PilotError('two providers are enabled, so the reviewer must come from the other one')
    if args.single_source_tested > args.single_source:
        raise PilotError('tested single-source findings cannot exceed single-source findings')
    record(unit, 'review', round=args.round, harness=args.harness, model=args.model,
           verdict=args.verdict, review_task=args.review_task, findings=args.findings,
           confirmed=args.confirmed, single_source=args.single_source,
           single_source_tested=args.single_source_tested)
    return 0


def cmd_event(args):
    unit = valid_unit(args.unit)
    if not assigned_arm(unit):
        raise PilotError(f'unit {unit} has no pilot arm')
    record(unit, args.kind, reason=args.reason)
    return 0


# ---- pace governor -----------------------------------------------------------

def read_snapshot(path, provider):
    if path:
        try:
            return json.loads(Path(path).read_text())
        except (OSError, ValueError):
            return None
    try:
        proc = subprocess.run(
            ['quota-axi', '--json', '--provider', provider, '--no-credential-refresh', '--max-age', '15m'],
            capture_output=True, text=True, timeout=float(os.environ.get('FM_PILOT_QUOTA_TIMEOUT', '8')))
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None
    try:
        return json.loads(proc.stdout)
    except ValueError:
        return None


def provider_row(snapshot, provider):
    rows = [r for r in (snapshot or {}).get('providers') or [] if r.get('provider') == provider]
    if not rows:
        return None
    if snapshot.get('schemaVersion') == 6:
        lane = 'codex-home' if provider == 'codex' else ''
        for key in (lane, 'default'):
            for row in rows:
                if row.get('accountKey') == key:
                    return row
        return None
    return rows[0]


def meter_reading(row):
    """(weekly percent remaining, weekly reset, credits remaining) or None."""
    if not row or (row.get('state') or {}).get('status') != 'fresh' or (row.get('state') or {}).get('stale'):
        return None
    weekly = [w for w in row.get('windows') or []
              if w.get('kind') == 'weekly' and isinstance(w.get('percentRemaining'), (int, float))]
    if not weekly:
        return None
    window = min(weekly, key=lambda w: w['percentRemaining'])
    credits = (row.get('credits') or {}).get('remaining')
    credits = credits if isinstance(credits, (int, float)) and credits >= 0 else None
    try:
        reset = parse_time(window.get('resetsAt'))
    except (TypeError, ValueError):
        return None
    return float(window['percentRemaining']), reset, credits


def day_start(now, anchor):
    """Start of the current 24 h period counted back from anchor (a reset)."""
    seconds = (anchor - now).total_seconds()
    periods = max(1, math.ceil(seconds / 86400)) if seconds > 0 else 1
    start = anchor - dt.timedelta(days=periods)
    return start if start <= now else now


def spent_today(provider, field, start, current):
    baseline = None
    for sample in read_jsonl(pilot_dir() / 'meter.jsonl'):
        if sample.get('provider') != provider or not isinstance(sample.get(field), (int, float)):
            continue
        try:
            at = parse_time(sample['at'])
        except (KeyError, ValueError):
            continue
        if at >= start:
            baseline = sample[field]
            break
    return max(0.0, (baseline if baseline is not None else current) - current)


def pace(doc, provider, arm, work, effort, snapshot, now):
    budgets = ((doc.get('pilot') or {}).get('budgets') or {}).get(provider) or {}
    reading = meter_reading(provider_row(snapshot, provider))
    result = {'provider': provider, 'arm': arm or None, 'work': work, 'effort': effort}
    if reading is None:
        result.update(verdict='launch', mode='unknown', reason='meter unknown; treated as neutral')
        return result
    percent, reset, credits = reading
    append_jsonl(pilot_dir() / 'meter.jsonl',
                 {'at': iso(now), 'provider': provider, 'weekly_percent': percent, 'credits': credits,
                  'reset': iso(reset)})
    floor = float(budgets.get('floor_percent', 0))
    credit_cfg = budgets.get('credits') or {}
    result.update(weekly_percent=percent, weekly_reset=iso(reset), floor_percent=floor, credits=credits)
    if percent > floor:
        available = percent - floor
        days = max(1.0, (reset - now).total_seconds() / 86400)
        spent = spent_today(provider, 'weekly_percent', day_start(now, reset), percent)
        result.update(mode='allowance', unit='percent')
    elif credit_cfg and credits is not None and now < parse_time(credit_cfg['until']):
        result.update(mode='credits', unit='credits')
        payable = credit_cfg.get('arms') or list(ARMS)
        if arm not in payable:
            result.update(verdict='stop', reason=f'additional credits pay only the {", ".join(payable)} arm')
            return result
        reserve = float(credit_cfg['start']) - float(credit_cfg['cap'])
        available = credits - reserve
        until = parse_time(credit_cfg['until'])
        days = max(1.0, (until - now).total_seconds() / 86400)
        spent = spent_today(provider, 'credits', day_start(now, until), credits)
        result.update(credits_reserve=reserve)
    else:
        result.update(verdict='stop', mode='floor', reason=f'weekly allowance at or below the {floor:g}% floor')
        return result
    if available <= 0:
        result.update(verdict='stop', available=0, reason='no budget above the reserve')
        return result
    daily = available / days
    ratio = spent / daily if daily > 0 else math.inf
    result.update(available=round(available, 3), days_to_reset=round(days, 3), daily_budget=round(daily, 3),
                  spent_today=round(spent, 3), pace_ratio=round(ratio, 3))
    lowered = effort_step(effort, 'claude', -1) if effort else None
    if ratio < 1:
        result.update(verdict='launch', reason='within pace')
    elif ratio < 1.5 and lowered:
        result.update(verdict='lower-effort', effort=lowered, reason='over pace: lower effort first')
    elif work == 'self-repair':
        result.update(verdict='defer', reason='over pace: plan points go before self-repair')
    else:
        result.update(verdict='lower-effort' if lowered else 'launch', effort=lowered or effort,
                      reason='over pace: plan point launches at the lowest available effort')
    return result


def cmd_pace(args):
    _, doc = load_matrix()
    arm = args.arm
    if not arm and args.unit:
        arm = assigned_arm(valid_unit(args.unit)) or ''
    snapshot = read_snapshot(args.snapshot, args.provider)
    result = pace(doc, args.provider, arm, args.work, args.effort, snapshot, now_utc())
    for key, value in result.items():
        if value is not None:
            print(f'{key}: {value}')
    return 75 if result['verdict'] in ('defer', 'stop') else 0


# ---- report ------------------------------------------------------------------

def usage_of(tasks):
    from fm_task_usage import SessionTotals, read, validated_usage
    totals = SessionTotals()
    incomplete = False
    for task in dict.fromkeys(tasks):
        raw = read(data_dir() / task / 'usage.json')
        doc = validated_usage(raw, summary_only=True)
        totals.add(task, doc)
        incomplete |= bool(doc.get('unknown')) or not doc.get('by')
    summary = totals.coverage(incomplete)
    return dict(summary, usd=round(sum(r['usd'] for r in totals.rows), 4) if totals.rows else None,
                usd_basis='api-list-price', tokens=sum(r['tokens'] for r in totals.rows) if totals.rows else None,
                usage_complete=summary['usd_complete'])


def summarize(events):
    units = {}
    for event in events:
        unit = event.get('unit')
        if not unit:
            continue
        row = units.setdefault(unit, {
            'unit': unit, 'arm': None, 'work': None, 'category': None, 'provider': None, 'model': None,
            'effort': None, 'launches': 0, 'escalations': 0, 'strong_escalations': 0, 'review_rounds': 0, 'findings': 0,
            'confirmed': 0, 'single_source': 0, 'single_source_tested': 0, 'review_tasks': [],
            'rework': 0, 'defects': 0, 'accepted': False, 'verdict': None})
        kind = event.get('event')
        if kind == 'assign' and row['arm'] is None:
            row['arm'] = event.get('arm')
            row['work'] = event.get('work')
        elif kind == 'launch':
            row['launches'] += 1
            for key in ('provider', 'model', 'effort'):
                row[key] = event.get(key)
            row['category'] = event.get('category') or row['category']
        elif kind == 'escalate':
            row['escalations'] += 1
            if event.get('kind') == 'strong-tier':
                row['strong_escalations'] += 1
        elif kind == 'review':
            row['review_rounds'] = max(row['review_rounds'], int(event.get('round') or 0))
            for key in ('findings', 'confirmed', 'single_source', 'single_source_tested'):
                row[key] += int(event.get(key) or 0)
            if event.get('review_task'):
                row['review_tasks'].append(event['review_task'])
            row['verdict'] = event.get('verdict')
        elif kind == 'rework':
            row['rework'] += 1
        elif kind == 'defect':
            row['defects'] += 1
        elif kind == 'accept':
            row['accepted'] = True
    for row in units.values():
        row.update(usage_of([row['unit'], *row['review_tasks']]))
    return [units[u] for u in sorted(units)]


def arm_stats(rows):
    stats = {}
    for arm in ARMS:
        mine = [r for r in rows if r['arm'] == arm]
        accepted = [r for r in mine if r['accepted']]
        costed = [r for r in accepted if r['usage_complete'] and r['usd'] is not None]
        scoped = [r for r in mine if r['category'] == 'scoped' and r['launches']]
        findings = sum(r['findings'] for r in mine)
        stats[arm] = {
            'units': len(mine),
            'accepted': len(accepted),
            'priced_accepted': len(costed),
            'usd_per_accepted': (round(sum(r['usd'] for r in costed) / len(costed), 4)
                                 if costed and len(costed) == len(accepted) else None),
            'defect_rate': round(sum(1 for r in accepted if r['defects']) / len(accepted), 4) if accepted else None,
            'scoped_units': len(scoped),
            'scoped_escalation_rate': round(sum(1 for r in scoped if r['strong_escalations']) / len(scoped), 4) if scoped else None,
            'confirmed_finding_rate': round(sum(r['confirmed'] for r in mine) / findings, 4) if findings else None,
            'second_round_rate': round(sum(1 for r in mine if r['review_rounds'] >= 2) / max(1, sum(1 for r in mine if r['review_rounds'])), 4) if any(r['review_rounds'] for r in mine) else None,
            'untested_single_source': sum(r['single_source'] - r['single_source_tested'] for r in mine),
        }
    return stats


def decisions(stats):
    """The pilot's pre-registered decision rules ("Cadenas de modelos y relevos")."""
    control, treatment = stats['control'], stats['treatment']
    out = []
    enough = control['accepted'] >= 40 and treatment['accepted'] >= 40
    if not enough:
        out.append('adopt: undecided - need at least 40 accepted units per arm '
                   f'(control {control["accepted"]}, treatment {treatment["accepted"]})')
    elif None in (control['usd_per_accepted'], treatment['usd_per_accepted'], control['defect_rate'], treatment['defect_rate']):
        out.append('adopt: undecided - cost or defect data incomplete')
    else:
        cheap = treatment['usd_per_accepted'] <= 0.6 * control['usd_per_accepted']
        safe = treatment['defect_rate'] - control['defect_rate'] <= 0.05
        out.append('adopt: yes' if cheap and safe else
                   f'adopt: no - cost ratio {treatment["usd_per_accepted"] / control["usd_per_accepted"]:.2f}, '
                   f'defect delta {treatment["defect_rate"] - control["defect_rate"]:+.3f}')
        if treatment['defect_rate'] - control['defect_rate'] > 0.05:
            out.append('scoped: raise to the medium tier - defects worse by more than 5 points')
    rate = treatment['scoped_escalation_rate']
    if rate is not None and rate > 0.30:
        out.append('scoped: restrict the cheap tier to scout and simple - more than 30% of scoped units escalated to the strong tier')
    confirmed = treatment['confirmed_finding_rate']
    second = treatment['second_round_rate']
    if (confirmed is not None and confirmed < 0.5) or (second is not None and second > 0.5):
        out.append('review: limit the final review to hard units - few confirmed findings or frequent second rounds')
    if treatment['untested_single_source'] or control['untested_single_source']:
        out.append('review: single-source findings without a verifying test remain open')
    return out


def cmd_report(args):
    # The pilot also runs under Python isolated mode.
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    rows = summarize(read_jsonl(ledger_path()))
    stats = arm_stats(rows)
    rules = decisions(stats)
    if args.json:
        json.dump({'units': rows, 'arms': stats, 'decisions': rules}, sys.stdout, indent=1)
        sys.stdout.write('\n')
        return 0
    cols = ('unit', 'arm', 'work', 'category', 'provider', 'model', 'effort', 'usd', 'tokens',
            'review_rounds', 'escalations', 'rework', 'defects', 'accepted')
    print('\t'.join(cols) + '\tlist_price_coverage\tunpriced_models\tcodex_credit_estimate')
    for row in rows:
        meter = row['credits']
        amount = meter['observed'] if meter['observed'] is not None else '-'
        scope = 'complete' if meter['complete'] else 'partial' if meter['observed_sessions'] else 'unknown'
        credit = f"{amount} ({meter['observed_sessions']}/{meter['total_sessions']}, {scope})"
        models = ','.join(m or 'unknown' for m in row['unpriced_models']) or '-'
        print('\t'.join('-' if row[c] is None else str(row[c]) for c in cols),
              'complete' if row['usage_complete'] else 'partial', models, credit, sep='\t')
    for arm in ARMS:
        print(f'arm {arm}: ' + ', '.join(f'{k}={v}' for k, v in stats[arm].items()))
    for line in rules:
        print(f'decision {line}')
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(prog='fm-pilot.py', description='model-chain A/B pilot')
    sub = parser.add_subparsers(dest='cmd', required=True)
    p = sub.add_parser('matrix')
    p.add_argument('--arm', default='', choices=('', *ARMS))
    p.set_defaults(func=cmd_matrix)
    p = sub.add_parser('assign')
    p.add_argument('unit')
    p.add_argument('--arm', default='auto', choices=('auto', *ARMS))
    p.add_argument('--work', default='plan', choices=('plan', 'self-repair'))
    p.set_defaults(func=cmd_assign)
    p = sub.add_parser('arm-of')
    p.add_argument('unit')
    p.set_defaults(func=cmd_arm_of)
    p = sub.add_parser('check-unit')
    p.add_argument('brief')
    p.set_defaults(func=cmd_check_unit)
    p = sub.add_parser('record-launch')
    p.add_argument('unit')
    p.add_argument('--harness', required=True)
    p.add_argument('--model', default='')
    p.add_argument('--effort', default='')
    p.add_argument('--provider', default='')
    p.add_argument('--category', default='')
    p.add_argument('--pace', default='')
    p.add_argument('--relaunch', action='store_true')
    p.add_argument('--launch-kind', default='', choices=('', 'fresh', 'relaunch'))
    p.set_defaults(func=cmd_record_launch)
    p = sub.add_parser('escalate')
    p.add_argument('unit')
    p.add_argument('--failure-log', required=True)
    p.add_argument('--tried', required=True)
    p.set_defaults(func=cmd_escalate)
    p = sub.add_parser('reviewer')
    p.add_argument('unit')
    p.set_defaults(func=cmd_reviewer)
    p = sub.add_parser('review')
    p.add_argument('unit')
    p.add_argument('--round', type=int, required=True)
    p.add_argument('--harness', required=True)
    p.add_argument('--model', required=True)
    p.add_argument('--verdict', required=True, choices=('approve', 'changes'))
    p.add_argument('--review-task', default=None)
    p.add_argument('--findings', type=int, default=0)
    p.add_argument('--confirmed', type=int, default=0)
    p.add_argument('--single-source', type=int, default=0)
    p.add_argument('--single-source-tested', type=int, default=0)
    p.set_defaults(func=cmd_review)
    p = sub.add_parser('event')
    p.add_argument('unit')
    p.add_argument('kind', choices=('accept', 'rework', 'defect'))
    p.add_argument('--reason', default=None)
    p.set_defaults(func=cmd_event)
    p = sub.add_parser('pace')
    p.add_argument('--provider', required=True)
    p.add_argument('--arm', default='', choices=('', *ARMS))
    p.add_argument('--work', default='plan', choices=('plan', 'self-repair'))
    p.add_argument('--effort', default='')
    p.add_argument('--snapshot', default='')
    p.add_argument('--unit', default='')
    p.set_defaults(func=cmd_pace)
    p = sub.add_parser('report')
    p.add_argument('--json', action='store_true')
    p.set_defaults(func=cmd_report)
    args = parser.parse_args(argv)
    try:
        return args.func(args)
    except PilotError as exc:
        print(f'fm-pilot: {exc}', file=sys.stderr)
        return 2


if __name__ == '__main__':
    sys.exit(main())
