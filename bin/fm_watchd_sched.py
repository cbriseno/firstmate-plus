"""Deadline heap for the resident watcher (bin/fm-watchd.py).

Cadences stay in the mtime of the marker files the Bash actions already
write (state/.last-check, state/.pane-observed and the others), so a
restart of either watcher neither advances nor delays a deadline. A
deadline is seeded from its marker's mtime; when it expires the marker is
read again, and a marker that moved meanwhile reschedules instead of
firing. That re-read is one stat per expiry and needs no per-marker watch.

A deadline is one of:
- marker + seconds: due at mtime(marker) + seconds; seconds may be a
  callable for a cadence that backs off (the heartbeat);
- due_fn: a callable returning an absolute due time or None, for records
  that carry their own due times (state/.watch-scan-waits);
- seconds alone: a fixed period from the last firing.

Entries are invalidated lazily by generation, so rescheduling is O(log n).
"""

import heapq
import itertools
import os
import time


class Deadline(object):
    __slots__ = ("producer", "marker", "seconds", "label", "due_fn")

    def __init__(self, producer, marker, seconds, label, due_fn=None):
        self.producer = producer
        self.marker = marker
        self.seconds = seconds
        self.label = label
        self.due_fn = due_fn

    def period(self):
        value = self.seconds() if callable(self.seconds) else self.seconds
        return max(int(value or 0), 1)


def marker_mtime(path):
    try:
        return os.stat(path).st_mtime
    except OSError:
        return None


FAR = float("inf")


class Scheduler(object):
    def __init__(self, clock=time.time, mtime=marker_mtime, fresh_mtime=None):
        self.clock = clock
        self.mtime = mtime
        self.fresh_mtime = fresh_mtime or mtime
        self.heap = []
        self.generation = {}
        self.counter = itertools.count()
        self.due_at = {}

    def _due(self, deadline, fresh=False):
        if deadline.due_fn is not None:
            due = deadline.due_fn()
            return FAR if due is None else due
        if deadline.marker is None:
            return None
        seen = (self.fresh_mtime if fresh else self.mtime)(deadline.marker)
        if seen is None:
            # A missing marker means the Bash owner would run at once.
            return self.clock()
        return seen + deadline.period()

    def seed(self, deadline, due=None):
        """(Re)schedule from the marker, or one period from now without one."""
        key = (deadline.producer, deadline.label)
        if due is None:
            due = self._due(deadline)
        if due is None:
            due = self.clock() + deadline.period()
        generation = self.generation.get(key, 0) + 1
        self.generation[key] = generation
        self.due_at[key] = due
        if due != FAR:
            heapq.heappush(self.heap, (due, next(self.counter), generation, deadline))
        return due

    def next_due(self):
        while self.heap:
            due, _n, generation, deadline = self.heap[0]
            if self.generation.get((deadline.producer, deadline.label)) != generation:
                heapq.heappop(self.heap)
                continue
            return due
        return None

    def timeout(self):
        due = self.next_due()
        if due is None:
            return None
        return max(0.0, due - self.clock())

    def expired(self):
        """Deadlines that are really due now; moved markers reschedule."""
        now = self.clock()
        fired = []
        while True:
            due = self.next_due()
            if due is None or due > now:
                break
            _due, _n, _generation, deadline = heapq.heappop(self.heap)
            actual = self._due(deadline, fresh=True)
            if actual is not None and actual > now + 0.5:
                self.seed(deadline, actual)
                continue
            fired.append(deadline)
            # A fired action restamps its marker. The shadow does not act, so
            # it assumes that restamp; the next expiry re-reads the real one.
            self.seed(deadline, now + deadline.period())
        return fired

    def is_due(self, deadline, tolerance=0.0):
        key = (deadline.producer, deadline.label)
        due = self._due(deadline)
        if due is None:
            # A fixed period: due as scheduled from its last firing.
            due = self.due_at.get(key)
            if due is None:
                return False
        return due <= self.clock() + tolerance
