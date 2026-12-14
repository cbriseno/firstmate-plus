"""In-memory index for the resident watcher (bin/fm-watchd.py).

The index reads Firstmate's existing state formats and never writes them.
It keeps one stat identity per declared path, so an adapter event that
changes nothing (a repeated attribute event, a scan race) is dropped, and
it follows the two append-only records the shadow attributes:

- state/.wake-queue: one row per line, epoch TAB seq TAB kind TAB key TAB
  payload (bin/fm-wake-lib.sh owns the format and its lock). The queue is
  rewritten on acknowledgement, so new rows are those whose (epoch, seq)
  pair was not present before, not those past a byte offset.
- state/.watch-deliveries.log: one delivered wake per line, appended by
  wake() (bin/fm-push-transition-lib.sh). Only growth is read.
"""

import os

from fm_watchd_fs import identity

SEEN_LIMIT = 20000


class Index(object):
    def __init__(self):
        self.entries = {}

    def seed(self, path, ident=False):
        """Record path's identity; ident, when known, saves the lstat."""
        if ident is False:
            ident = identity(path)
        if ident is None:
            self.entries.pop(path, None)
        else:
            self.entries[path] = ident
        return ident

    def update(self, path, kind):
        """Effective change kind after comparing identities, or None."""
        old = self.entries.get(path)
        new = identity(path)
        if new is None:
            if old is None and kind != "delete":
                return None
            self.entries.pop(path, None)
            return "delete" if old is not None else None
        self.entries[path] = new
        if old is None:
            return "create"
        if old[0] != new[0]:
            return "create"
        if old[1] != new[1]:
            return "modify"
        if old[2] != new[2]:
            return "attrib"
        return None

    def mtime(self, path):
        ident = self.entries.get(path)
        if ident is None:
            ident = self.seed(path)
        return None if ident is None else ident[2] / 1e9


class QueueRow(object):
    __slots__ = ("epoch", "seq", "kind", "key", "payload")

    def __init__(self, epoch, seq, kind, key, payload):
        self.epoch = epoch
        self.seq = seq
        self.kind = kind
        self.key = key
        self.payload = payload

    def ident(self):
        return "%s-%s" % (self.epoch, self.seq)


def parse_queue(text):
    rows = []
    for line in text.splitlines():
        fields = line.split("\t", 4)
        if len(fields) != 5:
            continue
        epoch, seq, kind, key, payload = fields
        if not (epoch.isdigit() and seq.isdigit()):
            continue
        rows.append(QueueRow(int(epoch), int(seq), kind, key, payload))
    return rows


def read_text(path):
    try:
        with open(path, "rb") as stream:
            return stream.read().decode("utf-8", "surrogateescape")
    except OSError:
        return ""


class QueueReader(object):
    def __init__(self, path):
        self.path = path
        self.seen = set()
        self.order = []
        for row in parse_queue(read_text(path)):
            self._remember(row.ident())

    def _remember(self, ident):
        self.seen.add(ident)
        self.order.append(ident)
        if len(self.order) > SEEN_LIMIT:
            drop = self.order[:len(self.order) - SEEN_LIMIT]
            self.order = self.order[len(drop):]
            for old in drop:
                self.seen.discard(old)

    def new_rows(self):
        fresh = []
        for row in parse_queue(read_text(self.path)):
            ident = row.ident()
            if ident in self.seen:
                continue
            self._remember(ident)
            fresh.append(row)
        return fresh


class AppendReader(object):
    """Lines appended to a log since the last read; restarts on truncation."""

    def __init__(self, path):
        self.path = path
        self.offset = 0
        self.inode = None
        self.partial = b""
        try:
            info = os.stat(path)
            self.offset = info.st_size
            self.inode = info.st_ino
        except OSError:
            pass

    def new_lines(self):
        try:
            info = os.stat(self.path)
        except OSError:
            self.offset, self.inode, self.partial = 0, None, b""
            return []
        if info.st_ino != self.inode or info.st_size < self.offset:
            self.offset, self.inode, self.partial = 0, info.st_ino, b""
        if info.st_size == self.offset:
            return []
        try:
            with open(self.path, "rb") as stream:
                stream.seek(self.offset)
                data = stream.read(info.st_size - self.offset)
        except OSError:
            return []
        self.offset += len(data)
        data = self.partial + data
        lines = data.split(b"\n")
        self.partial = lines.pop()
        return [line.decode("utf-8", "surrogateescape") for line in lines if line]
