#!/usr/bin/env python3
"""refresh-active STATE DATA shares one rollout index for an active roster.
refresh TASK_DIR writes usage.json from sessions.jsonl; unchanged launch
records and transcript sizes reuse the cache. Watcher slow checks, Claude turn ends and teardown refresh; snapshots only aggregate
cached files. Per-session records carry the transcript identity, launch metadata,
price snapshot, and model/effort breakdown; request aggregation deduplicates
(harness, session_id) across tasks. Legacy caches without identities remain
aggregated but are marked unknown until refreshed. Claude closing totals identify
incomplete message data. Codex groups rollouts sharing session_meta.session_id
and counts a response ID once. tokens_complete concerns recorded requests;
priced_tokens and unpriced_models describe list-price coverage.
credits.observed sums each Codex session's last observed closing_credits once
(client-reported thread estimates in millionths of a credit). Its coverage
counts observed and identified Codex sessions, unbound launches and tasks with
unknown identities separately. No readings means null. Balance, token counts
and dollar prices are never evidence of credits. No account totals are kept.
Pricing is a pinned API list-price estimate, not a bill. The versioned price file
is fm_task_prices.json; retain old snapshots in usage.json. Codex sibling lookup
caches each rollout's session id in the data folder's .codex-rollout-index.json. FM_PRICE_MAX_AGE_DAYS
sets the stale warning threshold (default 30 days). Standard API pricing is
assumed; other service tiers and undisclosed cache retention are unknown.
"""
from collections import Counter
from datetime import date, datetime
import hashlib
import json
import math
import os
from pathlib import Path
import sys
import tempfile

PRICE_FILE = Path(__file__).with_name('fm_task_prices.json')
CATEGORIES = ('input', 'cache_read', 'output', 'cache_write_5m', 'cache_write_1h')


def pricing_warning(pricing):
    try:
        limit = max(0, int(os.environ.get('FM_PRICE_MAX_AGE_DAYS', '30')))
        return (date.today() - date.fromisoformat(pricing['verified'])).days > limit
    except (ValueError, KeyError, TypeError):
        return True


def read(path, default=None):
    try:
        return json.loads(Path(path).read_text())
    except (OSError, ValueError):
        return default


def closing_credits(session):
    sample = session.get('closing_credits')
    thread = session.get('thread_id') or session.get('session_id')
    if (session.get('harness') != 'codex' or not isinstance(thread, str) or not thread
            or not isinstance(sample, dict) or sample.get('thread_id') != thread
            or type(sample.get('micros')) is not int or not 0 <= sample['micros'] < 2**63):
        return None
    try:
        stamp = datetime.fromisoformat(sample['observed_at'].replace('Z', '+00:00'))
        if stamp.tzinfo is None:
            return None
    except (ValueError, TypeError, KeyError, AttributeError):
        return None
    return {k: sample[k] for k in ('thread_id', 'micros', 'observed_at')}


def coverage(values, sessions, unknown, unbound=0, unknown_tasks=0):
    codex_sessions = [s for s in sessions if s['harness'] == 'codex']
    samples = [v for s in codex_sessions if (v := closing_credits(s)) is not None]
    credits = dict(basis='codex-thread-estimate',
                   observed=sum(s['micros'] for s in samples) / 1e6 if samples else None,
                   observed_sessions=len(samples), total_sessions=len(codex_sessions),
                   unbound_launches=unbound, unknown_tasks=unknown_tasks,
                   complete=bool(samples) and len(samples) == len(codex_sessions) and not unbound and not unknown_tasks)
    missing = {r.get('model') for r in values if 'missing-price' in r.get('price_unknown', [])}
    return dict(credits=credits, tokens_complete=not unknown,
                priced_tokens=sum(r['tokens'] for r in values if r['usd_known']),
                unpriced_models=sorted(missing, key=lambda m: m or ''),
                usd_complete=not unknown and all(r['usd_known'] for r in values))


def read_usage(path):
    return validated_usage(read(path))


def validated_usage(usage, *, summary_only=False):
    if not isinstance(usage, dict):
        return {}
    values, unknown = usage.get('by', []), usage.get('unknown', [])
    if not isinstance(values, list) or not isinstance(unknown, list):
        return {}
    if any(not isinstance(reason, str) for reason in unknown):
        return {}
    details = usage.get('sessions', [])
    if not isinstance(details, list) or any(
            not isinstance(item, dict) or not isinstance(item.get('session_id'), str)
            or item.get('harness') not in ('codex', 'claude')
            or not isinstance(item.get('by'), list) for item in details):
        return {}
    # The pilot also accepts old, abbreviated task totals for which only
    # tokens and USD were retained. They cannot contribute session credits.
    abbreviated = summary_only and 'sessions' not in usage
    fields = ('usd', 'tokens') if abbreviated else ('usd', 'tokens', 'output_tokens', 'sessions')
    for value in values + [row for item in details for row in item['by']]:
        if not isinstance(value, dict):
            return {}
        if any(not isinstance(value.get(k), (str, type(None)))
               for k in ('harness', 'model', 'effort')):
            return {}
        if not abbreviated and any(k not in value for k in ('harness', 'model', 'effort')):
            return {}
        if not isinstance(value.get('usd_known'), bool):
            return {}
        if not isinstance(value.get('price_unknown', []), list):
            return {}
        if any(type(value.get(k)) not in (int, float) or
               (isinstance(value[k], float) and not math.isfinite(value[k])) or value[k] < 0
               for k in fields):
            return {}
    if isinstance(usage.get('pricing'), dict):
        usage['pricing_stale'] = pricing_warning(usage['pricing'])
    for item in details:
        if 'closing_credits' in item:
            item['closing_credits'] = closing_credits(item)
        if isinstance(item.get('pricing'), dict):
            item['pricing_stale'] = pricing_warning(item['pricing'])
    return usage


def records(path):
    with path.open(encoding='utf-8', errors='replace') as stream:
        for line in stream:
            try:
                yield json.loads(line)
            except ValueError:
                continue  # A running harness may have an unfinished last line.


def bucket(rows, harness, model, effort):
    key = (harness, model, effort)
    return rows.setdefault(key, dict(harness=harness, model=model, effort=effort,
        usd=0., tokens=0, output_tokens=0, sessions=0, usd_known=True, breakdown=[], price_unknown=[]))


def charge(row, amounts, pricing, tier='standard', multipliers=None):
    rates = pricing.get('models', {}).get(row['model'])
    if (not isinstance(rates, list) or len(rates) < len(amounts)
            or any(type(p) not in (int, float) or p < 0 or not math.isfinite(p)
                   for p in rates[:len(amounts)])):
        rates = None
    row['tokens'] += sum(amounts)
    row['output_tokens'] += amounts[2]
    row['usd_known'] &= rates is not None
    if rates is None and 'missing-price' not in row['price_unknown']:
        row['price_unknown'].append('missing-price')
    factors = multipliers or [1] * len(amounts)
    if rates is not None:
        rates = [p * f for p, f in zip(rates, factors)]
    entry = next((x for x in row['breakdown'] if x['tier'] == tier), None)
    if entry is None:
        entry = dict(tier=tier, tokens=dict.fromkeys(CATEGORIES, 0), rates_per_million=dict(zip(CATEGORIES, rates or [])), usd=0.)
        row['breakdown'].append(entry)
    for name, amount in zip(CATEGORIES, amounts):
        entry['tokens'][name] += amount
    if rates is not None:
        cost = sum(a * p for a, p in zip(amounts, rates)) / 1e6
        row['usd'] += cost
        entry['usd'] += cost


def claude(paths, session, pricing):
    rows, seen, final = {}, set(), None
    for path in paths:
        effort = session.get('effort')
        for event in records(path):
            if event.get('type') == 'api-request':
                params = event.get('params') or {}
                effort = (params.get('output_config') or {}).get('effort') or effort
            elif event.get('type') == 'cost-state' and path == paths[0]:
                final = event
            elif event.get('type') == 'assistant':
                message = event.get('message') or {}
                usage = message.get('usage')
                if not usage or not message.get('id') or message['id'] in seen:
                    continue
                seen.add(message['id'])
                if path == paths[0]:
                    final = None  # A resumed session has outgrown its closing total.
                model = message.get('model') or session.get('model')
                creation = usage.get('cache_creation') or {}
                w1 = creation.get('ephemeral_1h_input_tokens', 0)
                amounts = [usage.get('input_tokens', 0), usage.get('cache_read_input_tokens', 0),
                    usage.get('output_tokens', 0), creation.get('ephemeral_5m_input_tokens', usage.get('cache_creation_input_tokens', 0) - w1), w1]
                long = model == 'claude-haiku-5-5' and sum(amounts) - amounts[2] > 100000
                charge(bucket(rows, 'claude', model, effort), amounts, pricing,
                       'prompt > 100000' if long else 'standard', [5] * 5 if long else None)
    # Closing summaries may contain usage without per-request tier or cache TTL.
    # Do not invent a reproducible allocation from their costUSD.
    incomplete = bool(final and final.get('hasUnknownModelCost'))
    if final:
        for model, usage in final.get('modelUsage', {}).items():
            matches = [r for r in rows.values() if r['model'] == model]
            recorded = sum(usage.get(k, 0) for k in ('inputTokens', 'outputTokens', 'cacheReadInputTokens', 'cacheCreationInputTokens'))
            if recorded != sum(r['tokens'] for r in matches):
                incomplete = True
    return list(rows.values()), True, incomplete


def codex(paths, session, pricing):
    rows, seen = {}, set()
    for path in paths:
        model, effort = session.get('model'), session.get('effort')
        for event in records(path):
            payload = event.get('payload') or {}
            if event.get('type') == 'turn_context':
                model = payload.get('model') or model
                effort = payload.get('effort') or payload.get('reasoning_effort') or effort
            elif event.get('type') == 'token_usage_record':
                response = payload.get('response_id')
                if isinstance(response, str) and response:
                    if response in seen:
                        continue
                    seen.add(response)
                usage = payload.get('usage') or {}
                cached = usage.get('cached_input_tokens', 0)
                writes = usage.get('cache_write_input_tokens', 0)
                inputs = usage.get('input_tokens', 0)
                row = bucket(rows, 'codex', payload.get('model') or model, effort)
                long = inputs > 272000
                charge(row, [inputs - cached, cached, usage.get('output_tokens', 0)], pricing,
                       'prompt > 272000' if long else 'standard', [2, 2, 1.5] if long else None)
                if writes:  # Retention and overlap with input are not identified.
                    row['usd_known'] = False
                    if 'cache-write-retention-unknown' not in row['price_unknown']:
                        row['price_unknown'].append('cache-write-retention-unknown')
    return list(rows.values()), False, False


class RolloutIndex:
    """Session id of every Codex rollout under a sessions root. A rollout's first
    record never changes, so ids persist in CACHE by path and only new files are
    read: sibling lookup costs a directory listing, not a read of each rollout."""

    def __init__(self, cache=None):
        self.cache, self.roots, self.saved = cache, {}, None

    def siblings(self, root, sid):
        ids = self.roots.get(str(root))
        if ids is None:
            ids = self.roots[str(root)] = self.load(root)
        return [Path(p) for p, known in ids.items() if known == sid]

    def load(self, root):
        if self.saved is None:
            saved = read(self.cache, {}) if self.cache else {}
            self.saved = saved if isinstance(saved, dict) else {}
        known = self.saved.get(str(root))
        known = known if isinstance(known, dict) else {}
        ids = {}
        for p in root.rglob('rollout-*.jsonl'):
            sid = known.get(str(p))
            if not sid:  # Unread, or its first record was not written yet.
                sid = next(records(p), {}).get('payload', {}).get('session_id')
            ids[str(p)] = sid
        kept = {p: sid for p, sid in ids.items() if sid}
        if self.cache and kept != known:
            self.saved[str(root)] = kept
            try:
                with tempfile.NamedTemporaryFile(mode='w', dir=Path(self.cache).parent, delete=False) as stream:
                    json.dump(self.saved, stream)
                Path(stream.name).replace(self.cache)
            except OSError:
                pass  # The index is only a cache; the next refresh reads again.
        return ids


def session_paths(session, index=None):
    path = Path(session['session'])
    if session['harness'] == 'claude':
        return [path] + sorted((path.parent / path.stem / 'subagents').glob('*.jsonl'))
    if session['harness'] == 'codex':
        sid = next(records(path), {}).get('payload', {}).get('session_id')
        root = next((p for p in path.parents if p.name == 'sessions'), path.parent)
        return sorted(set([path] + ((index or RolloutIndex()).siblings(root, sid) if sid else [])))
    return []


def calculate(folder, sessions=None, force=False, *, index=None):
    folder = Path(folder)
    source = folder / 'sessions.jsonl'
    source_sessions = sessions is None
    cacheable = source_sessions and not force
    if source_sessions:
        if not source.exists():
            return None
        sessions = list(records(source))
    inputs, unknown, seen, unbound = [], [], set(), 0
    # A preview supplies candidate sessions. Keep it read-only even when a
    # caller has no shared index. Ordinary refreshes retain the on-disk cache.
    if index is None:
        index = RolloutIndex(folder.parent / '.codex-rollout-index.json' if source_sessions else None)
    for session in sorted(sessions, key=lambda s: s.get('status') != 'active'):
        if not session.get('session'):
            unknown.append('no-session')
            unbound += session.get('harness') == 'codex'
            continue
        if str(Path(session['session']).resolve()) in seen:
            continue
        try:
            paths = session_paths(session, index)
            if paths and all(str(p.resolve()) in seen for p in paths):
                continue
            seen.update(str(p.resolve()) for p in paths)
            inputs.append((session, paths))
            if not paths:
                unknown.append('unsupported-harness')
        except OSError:
            inputs.append((session, [Path(session['session'])]))
            unknown.append('missing-session')
    sizes = {str(p): p.stat().st_size if p.exists() else None
             for p in [source] + [p for _, paths in inputs for p in paths]}
    target = folder / 'usage.json'
    previous = read_usage(target)
    # Another reading can replace one of exactly the same length.
    digest = hashlib.sha256(json.dumps(sessions, sort_keys=True).encode()).hexdigest()
    if (cacheable and 'sessions' in previous and previous.get('sessions_digest') == digest
            and previous.get('sizes') == sizes and previous.get('pricing') and
            read(target, {}).get('pricing_stale') == pricing_warning(previous['pricing'])):
        return previous
    pricing = previous.get('pricing') or read(PRICE_FILE, {})
    rows, estimated, details = {}, False, []
    for session, paths in inputs:
        if not paths:
            continue
        codex_session = session['harness'] == 'codex'
        main = Path(session['session'])
        if any(sizes[str(p)] is None for p in paths):
            unknown.append('missing-session')
            # A closing reading belongs to its durable launch even after the
            # private transcript is retired. Never recover tokens from it.
            sample = session.get('closing_credits')
            thread = sample.get('thread_id') if isinstance(sample, dict) else None
            if not codex_session or not thread or not main.name.endswith(f'-{thread}.jsonl'):
                unbound += codex_session
                continue
            values, estimate, incomplete, header = [], False, True, dict(id=thread)
        else:
            header = next(records(main), {}).get('payload', {}) if codex_session else {}
            values, estimate, incomplete = (codex if codex_session else claude)(paths, session, pricing)
        estimated |= estimate
        for value in values:
            value['sessions'] = 1
        # Codex rollout siblings share the session_meta id; Claude's main
        # transcript path is its stable identity, including across relaunches.
        sid = header.get('session_id') or header.get('id')
        identity = str(sid) if sid else str(Path(session['session']).resolve())
        detail = dict(session_id=identity, session=session['session'],
                      harness=session['harness'], model=session.get('model'),
                      effort=session.get('effort'), status=session.get('status', 'unknown'),
                      by=values, pricing=pricing, pricing_stale=pricing_warning(pricing),
                      estimated=estimate, unknown=['incomplete-usage'] if incomplete or not values else [])
        if codex_session:
            detail['thread_id'] = header.get('id') or sid
            detail['closing_credits'] = closing_credits(dict(session, thread_id=detail['thread_id']))
        details.append(detail)
        if incomplete or not values:
            unknown.append('incomplete-usage')
        for value in values:
            row = bucket(rows, value['harness'], value['model'], value['effort'])
            for field in ('usd', 'tokens', 'output_tokens'):
                row[field] += value[field]
            row['sessions'] += 1
            row['usd_known'] &= value['usd_known']
            row['price_unknown'].extend(x for x in value.get('price_unknown', []) if x not in row['price_unknown'])
            row['breakdown'].extend(value['breakdown'])
    result = dict(by=list(rows.values()), sessions=details, unknown=unknown, estimated=estimated, sizes=sizes,
                  unique_sessions=len(details), sessions_digest=digest,
                  pricing=pricing, pricing_stale=pricing_warning(pricing),
                  usd_basis='estimación a precio de lista')
    result.update(coverage(result['by'], details, unknown, unbound))
    if previous and not previous.get('pricing'):
        result['previous_unversioned'] = {k: previous.get(k) for k in ('by', 'unknown', 'estimated')}
    elif previous.get('previous_unversioned'):
        result['previous_unversioned'] = previous['previous_unversioned']
    return result


def refresh(folder, force=False, *, index=None):
    folder = Path(folder)
    target = folder / 'usage.json'
    # Backfill previews without writes; forced apply retains pinned prices.
    result = calculate(folder, force=force, index=index)
    if result is None or read(target) == result:
        return
    with tempfile.NamedTemporaryFile(mode='w', dir=folder, delete=False) as stream:
        json.dump(result, stream)
    Path(stream.name).replace(target)
    from fm_delivery import fleet_event
    fleet_event(folder.parent.parent, 'task.usage', folder.name, result)


def refresh_active(state, data):
    """Reuse sibling discovery during this pass. Each task still owns its cache."""
    state, data = Path(state), Path(data)
    index = RolloutIndex(data / '.codex-rollout-index.json')
    failed = False
    for meta in sorted(state.glob('*.meta')):
        if meta.name.startswith('.') or meta.is_symlink() or not meta.is_file():
            continue
        folder = data / meta.stem
        try:
            if folder.is_symlink():
                failed = True
                continue
            refresh(folder, index=index)
        except Exception:
            # The old watcher continued after an individual refresh failed.
            # Preserve that isolation without copying user content into logs.
            failed = True
    return int(failed)


class SessionTotals:
    """Share identities and coverage across the tasks in one request or pilot unit."""

    def __init__(self):
        self.sessions = {}
        self.unbound = self.unknown_tasks = 0
        self.rows = []

    def add(self, task_id, usage):
        sessions = usage.get('sessions')
        credits = usage.get('credits')
        missing = credits.get('unbound_launches') if isinstance(credits, dict) else None
        if type(missing) is int and missing >= 0:
            self.unbound += missing
        elif not isinstance(sessions, list) or usage.get('unknown'):
            self.unknown_tasks += 1
        if not isinstance(sessions, list):
            values = usage.get('by', [])
        else:
            values = []
            for session in sessions:
                identity = (session.get('harness'), session.get('session_id'))
                if not identity[1]:
                    self.unknown_tasks += 1
                    continue
                if identity in self.sessions:
                    saved = self.sessions[identity]
                    sample, prior = closing_credits(session), closing_credits(saved)
                    if sample and (not prior or sample['observed_at'] > prior['observed_at']):
                        saved['closing_credits'] = sample
                    continue
                self.sessions[identity] = dict(session, task=task_id)
                values.extend(session.get('by', []))
        self.rows.extend(values)
        return values

    def coverage(self, unknown):
        return coverage(self.rows, self.sessions.values(), unknown, self.unbound, self.unknown_tasks)


def aggregate(data, tasks, backlog, usages=None):
    rows, counts, unknown, prices = {}, Counter(), [], []
    totals = SessionTotals()
    for task in tasks:
        task_id = task['key'][5:]
        usage = usages.get(task_id, {}) if usages is not None else read_usage(Path(data) / task_id / 'usage.json')
        values = usage.get('by', [])
        pricing = usage.get('pricing')
        if values:
            prices.append(dict(task=task_id, pricing=pricing, stale=pricing_warning(pricing) if pricing else None))
        reason = next(iter(usage.get('unknown') or []), None)
        state = ('no_agent' if backlog[task_id].get('kind') == 'captain' else 'not_started'
                 if task['backlog_state'] == 'queued' else 'unknown') if not values else (
                 'running' if task['backlog_state'] == 'in_flight' else 'counted')
        counts[state] += 1
        if state not in ('no_agent', 'not_started') and (reason or state == 'unknown'):
            unknown.append(dict(task=task_id, title=task['title'], reason=reason or 'no-session'))
        if not usage and state in ('no_agent', 'not_started'):
            continue
        if values and not isinstance(usage.get('sessions'), list):
            unknown.append(dict(task=task_id, title=task['title'], reason='session-identity-unavailable'))
        for value in totals.add(task_id, usage):
            row = bucket(rows, value['harness'], value['model'], value['effort'])
            for field in ('usd', 'tokens', 'output_tokens', 'sessions'):
                row[field] += value[field]
            row['usd_known'] &= value['usd_known']
            row['price_unknown'].extend(x for x in value.get('price_unknown', []) if x not in row['price_unknown'])
            row['breakdown'].extend(dict(part, pricing_version=pricing.get('version') if pricing else None, task=task_id)
                                    for part in value.get('breakdown', []))
    values = sorted(rows.values(), key=lambda r: -r['usd'])
    details = list(totals.sessions.values())
    result = dict(usd=round(sum(r['usd'] for r in values), 2), usd_basis='api-list-price',
        tokens=sum(r['tokens'] for r in values), output_tokens=sum(r['output_tokens'] for r in values),
        tasks=dict(counts), by=values, unknown=unknown, excludes=['coordinator'],
        pricing=prices, sessions=details, price_label='estimación a precio de lista')
    result.update(totals.coverage(unknown))
    for row in values:
        row['usd'] = round(row['usd'], 2)
    return result


if __name__ == '__main__':
    if sys.argv[1:] in (['--help'], ['-h']):
        print(__doc__)
        raise SystemExit(0)
    if len(sys.argv) == 4 and sys.argv[1] == 'refresh-active':
        raise SystemExit(refresh_active(*sys.argv[2:]))
    if len(sys.argv) != 3 or sys.argv[1] != 'refresh':
        raise SystemExit(__doc__)
    refresh(sys.argv[2])
