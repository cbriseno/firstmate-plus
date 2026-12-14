#!/usr/bin/env python3
# Measurement and threshold evaluation adapted from context-relay-lite
# (Copyright (c) 2026 cbriseno, MIT; see LICENSE).
"""Evaluate relay-lite thresholds from a transcript and print relay-lite.check.v1 JSON.

Usage: python3 fm_relay_check.py --json HOME < measurement.json
FM_TASK_ID selects worker thresholds. Otherwise the checker uses primary thresholds.
"""

import argparse
import fcntl
import json
import math
import os
from pathlib import Path
import sys
import tempfile


sys.dont_write_bytecode = True
from fm_relay_config import read_config


TAIL_BYTES = 4 << 20


def measurement(transcript):
    """Return the last call's harness, tokens and reported window; unknown is None."""
    harness = used = window = model = None
    with open(transcript, 'rb') as stream:
        stream.seek(max(0, os.path.getsize(transcript) - TAIL_BYTES))
        for raw in stream:
            try:
                row = json.loads(raw)
            except (ValueError, UnicodeDecodeError):
                continue
            if not isinstance(row, dict):
                continue
            payload = row.get('payload') if isinstance(row.get('payload'), dict) else {}
            message = row.get('message') if isinstance(row.get('message'), dict) else {}
            if row.get('type') == 'turn_context' and payload.get('model'):
                if model != payload['model']:
                    used = window = None
                model = payload['model']
            elif row.get('type') == 'event_msg' and payload.get('type') == 'token_count':
                info = payload.get('info') if isinstance(payload.get('info'), dict) else {}
                usage = info.get('last_token_usage') if isinstance(info.get('last_token_usage'), dict) else {}
                harness = 'codex'
                used = number(usage.get('input_tokens'))
                window = number(info.get('model_context_window'))
            elif row.get('type') == 'assistant' and not row.get('isSidechain'):
                harness = 'claude'
                current_model = message.get('model')
                if current_model:
                    model = current_model
                usage = message.get('usage')
                if isinstance(usage, dict):
                    values = [number(usage.get(key)) for key in
                              ('input_tokens', 'cache_creation_input_tokens', 'cache_read_input_tokens')]
                    used = sum(value or 0 for value in values) if any(value is not None for value in values) else None
                else:
                    used = None
                # Claude transcripts do not report a model window with this usage.
                window = None
    return harness, model, used, window


def compactions(transcript):
    """Return (count, model, lowest context before one) for this chat's compactions.

    A harness compacts on its own once the context passes its limit; a chat that
    compacted lost detail its relay note would have kept, and a threshold above
    that limit is never reached. Markers can sit anywhere in a resumed chat, so
    the whole transcript is scanned, parsing only candidate lines.
    """
    count, model, used, peak, peak_model = 0, None, None, None, None
    markers = (b'"compacted"', b'context_compacted', b'compact_boundary', b'turn_context', b'token_count')
    with open(transcript, 'rb') as stream:
        for raw in stream:
            if not any(marker in raw for marker in markers):
                continue
            try:
                row = json.loads(raw)
            except (ValueError, UnicodeDecodeError):
                continue
            if not isinstance(row, dict):
                continue
            payload = row.get('payload') if isinstance(row.get('payload'), dict) else {}
            if row.get('type') == 'turn_context' and payload.get('model'):
                model = payload['model']
            elif row.get('type') == 'event_msg' and payload.get('type') == 'token_count':
                info = payload.get('info') if isinstance(payload.get('info'), dict) else {}
                usage = info.get('last_token_usage') if isinstance(info.get('last_token_usage'), dict) else {}
                used = number(usage.get('input_tokens'))
            elif (row.get('type') == 'compacted'
                  or (row.get('type') == 'event_msg' and payload.get('type') == 'context_compacted')):
                count += 1
                if used is not None and (peak is None or used < peak or peak_model != model):
                    peak, peak_model = used, model
                used = None
            elif row.get('type') == 'system' and row.get('subtype') == 'compact_boundary':
                count += 1
                metadata = row.get('compactMetadata') if isinstance(row.get('compactMetadata'), dict) else {}
                before = number(metadata.get('preTokens'))
                if before is not None and (peak is None or before < peak or peak_model != model):
                    peak, peak_model = before, model
    return count, peak_model, peak


def read_compaction_points(path):
    try:
        with path.open(encoding='utf-8') as stream:
            points = json.load(stream)
            return points if isinstance(points, dict) else {}
    except (OSError, ValueError):
        return {}


def record_compaction(path, key, observed):
    with path.with_suffix('.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        points = read_compaction_points(path)
        point = number(points.get(key))
        if point is not None and point <= observed:
            return point
        points[key] = int(observed)
        with tempfile.NamedTemporaryFile(mode='w', dir=path.parent, encoding='utf-8',
                                         prefix=path.name + '.', delete=False) as stream:
            temporary = Path(stream.name)
            try:
                json.dump(points, stream, sort_keys=True)
                stream.close()
                temporary.replace(path)
            finally:
                temporary.unlink(missing_ok=True)
        return observed


def learned_limit(home, harness, model, observed, window=None):
    """Remember the lowest context at which HARNESS/MODEL compacted in this home.

    The relay must land before the harness compacts, so the effective token limit
    is 90% of that point when it is lower than the configured one. A harness
    compacts relative to its context window, which a launch can set, so a point
    is kept for the window it was seen with and binds only chats with that
    window; a point without a known window binds only chats without one.
    """
    path = Path(os.environ.get('FM_STATE_OVERRIDE') or Path(home) / 'state') / 'relay-lite-compaction.json'
    key = f'{harness}:{model}' + (f'@{int(window)}' if window else '')
    point = number(read_compaction_points(path).get(key))
    if observed and harness and model and (point is None or observed < point):
        try:
            point = record_compaction(path, key, observed)
        except OSError:
            point = observed
    return int(point * 0.9) if point else None


def number(value):
    if isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value) and value >= 0:
        return value
    return None


def evaluate(home, payload):
    role = 'worker' if os.environ.get('FM_TASK_ID') else 'primary'
    result = {'schema': 'relay-lite.check.v1', 'role': role, 'harness': None,
              'model': None, 'used_tokens': None, 'window_tokens': None,
              'percent_used': None, 'threshold_tokens': None, 'threshold_percent': None,
              'reached': [], 'state': 'unknown', 'reason': None}
    if payload.get('stop_hook_active'):
        result.update(state='skipped', reason='stop_hook_active')
        return result
    if role != 'worker' and os.path.realpath(payload.get('cwd') or os.getcwd()) != home:
        result.update(state='skipped', reason=f'outside_{role}_home')
        return result
    try:
        config = read_config(home)
    except (OSError, ValueError) as error:
        result.update(reason='configuration_unavailable', detail=str(error))
        return result
    if config is None:
        result['reason'] = 'configuration_absent'
        return result
    if config.get('enabled') is False:
        result.update(state='skipped', reason='disabled')
        return result
    try:
        harness, model, used, window = measurement(payload['transcript_path'])
        reported = payload.get('context_window')
        if not window and model and isinstance(reported, dict) and reported.get('model') == model:
            window = number(reported.get('tokens'))
        statusline = payload.get('statusline')
        if harness == 'claude' and isinstance(statusline, dict):
            source = statusline.get('transcript_path')
            native_model = statusline.get('model') or {}
            native_window = statusline.get('context_window') or {}
            if (source and os.path.realpath(source) == os.path.realpath(payload['transcript_path'])
                    and native_model.get('id') == model and statusline.get('session_id')):
                window = number(native_window.get('context_window_size'))
        result.update(harness=harness, model=model, used_tokens=used, window_tokens=window)
        if harness is None or used is None:
            result['reason'] = 'measurement_unavailable'
            return result
        thresholds = config.get('thresholds', {}).get(role, {}).get(harness, {})
        models = thresholds.get('models', {})
        if model in models:
            thresholds = {**thresholds, **models[model]}
        limit = number(thresholds.get('tokens'))
        if 'tokens' not in thresholds and role == 'primary':
            try:
                limit = number(int(config.get('threshold_tokens') or 0))
            except (ValueError, TypeError, OverflowError):
                limit = None
        percent = number(thresholds.get('percent'))
        invalid = (('tokens' in thresholds and limit is None) or
                   ('percent' in thresholds and (percent is None or percent > 100)))
        if percent is not None and percent > 100:
            percent = None
        enabled = (limit is not None and limit > 0) or (percent is not None and percent > 0)
        compacted, compacted_model, compacted_at = compactions(payload['transcript_path'])
        learned = None
        if enabled:
            same = compacted_model in (None, model)
            if not same:  # the point belongs to the model that compacted, whose window is unknown
                learned_limit(home, harness, compacted_model, compacted_at)
            learned = learned_limit(home, harness, model, compacted_at if same else None, window)
        if learned and limit is not None and limit > 0 and learned < limit:
            limit = learned
        result.update(threshold_tokens=limit, threshold_percent=percent,
                      percent_used=used * 100 / window if window else None, compactions=compacted)
        if limit is not None and limit > 0 and used >= limit:
            result['reached'].append('tokens')
        if percent is not None and percent > 0 and window and used * 100 >= percent * window:
            result['reached'].append('percent')
        if enabled and compacted:
            result['reached'].append('compacted')
        result['state'] = 'reached' if result['reached'] else 'below'
        if invalid:
            result['reason'] = 'invalid_threshold'
            if not result['reached']:
                result['state'] = 'unknown'
        elif percent and not window:
            result['reason'] = 'window_unavailable'
            if not result['reached']:
                result['state'] = 'unknown'
        return result
    except (OSError, ValueError, KeyError, TypeError, AttributeError, IndexError, OverflowError):
        result['reason'] = 'input_unavailable'
        return result



def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--json', action='store_true', required=True)
    parser.add_argument('home')
    args = parser.parse_args()
    try:
        payload = json.load(sys.stdin)
    except ValueError:
        payload = {}
    result = evaluate(os.path.realpath(args.home), payload if isinstance(payload, dict) else {})
    print(json.dumps(result, allow_nan=False))


if __name__ == '__main__':
    main()
