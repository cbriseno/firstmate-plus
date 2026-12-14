"""Original task age for work admission; fm-tasks-axi.sh owns operator help."""

import datetime as dt
from pathlib import Path
import sys

from fm_delivery import task_creation
from fm_work_poll import inputs as continuation_inputs


def original_creation(data, row):
    receipt = task_creation(data, row)
    return receipt['value'] if receipt else row.get('created')


def needs_review(created, at):
    if created in (None, '', '-'):
        return True
    try:
        value = dt.datetime.fromisoformat(created.replace('Z', '+00:00'))
    except (TypeError, ValueError, AttributeError):
        return True
    if value.tzinfo:
        remaining = dt.timedelta(days=7) - (at - value)
        if remaining < dt.timedelta(0):
            return True
        poll = continuation_inputs.get()
        if poll is not None:
            poll.observe_deadline(at.timestamp() + remaining.total_seconds())
        return False
    return (at.astimezone().date() - value.date()).days > 7


def verdict_current(recorded, at):
    """A plan verdict lasts seven days, the age that makes a task need one."""
    try:
        value = dt.datetime.fromisoformat(recorded.replace('Z', '+00:00'))
    except (TypeError, ValueError, AttributeError):
        return False
    if not value.tzinfo:
        return False
    remaining = dt.timedelta(days=7) - (at - value)
    if remaining <= dt.timedelta(0) or value > at:
        return False
    poll = continuation_inputs.get()
    if poll is not None:
        poll.observe_deadline(at.timestamp() + remaining.total_seconds())
    return True


if __name__ == '__main__':
    data, task, created = sys.argv[1:]
    created = original_creation(Path(data), dict(id=task, created=created.strip('"')))
    print('review' if needs_review(created, dt.datetime.now(dt.timezone.utc)) else 'current')
