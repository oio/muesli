"""The shared project list: one plain text file that the operator edits by hand.

One project per line, UTF-8. Blank lines and lines that start with `#` are
ignored. The gateway only ever appends a line: what the operator wrote
(comments, order, spelling) is never rewritten. The file is read again when
its modification time, size or identity changes, so an edit needs no restart.
A missing file is an empty list; the first add creates it (mode 600).
Names never go to the log: they can be the names of clients.
"""

import fcntl
import os
import threading
import unicodedata

MAX_NAME = 60            # characters, after normalising
MAX_FILE = 256 * 1024    # bytes read of the file; the rest is ignored
# Control characters, lone surrogates, line and paragraph separators, and format
# characters (zero-width ones, direction overrides, a BOM): invisible, so two names
# could look the same and not be.
REFUSED = ("Cc", "Cf", "Cs", "Zl", "Zp")


class InvalidName(Exception):
    pass


class TooMany(Exception):
    pass


class TooBig(OSError):
    """The file is over MAX_FILE: it is not appended to, as what is past the cap is unread."""


def normalise(name):
    """Trim, collapse inner whitespace, NFC. InvalidName for a name that is not a
    string, is empty, longer than MAX_NAME, has a control or format character or starts
    with `#`."""
    if not isinstance(name, str):
        raise InvalidName()
    name = unicodedata.normalize("NFC", name)
    if any(unicodedata.category(c) in REFUSED for c in name):
        raise InvalidName()
    name = unicodedata.normalize("NFC", " ".join(name.split()))
    if not name or len(name) > MAX_NAME or name.startswith("#"):
        raise InvalidName()
    return name


def fold(name):
    """What two spellings of one project have in common."""
    return unicodedata.normalize("NFC", name.casefold())


def readable(data):
    """The bytes that are parsed: all of them, or, for a file over MAX_FILE, the whole
    lines within the cap (the line that the cap cuts is dropped, not read as a name)."""
    if len(data) <= MAX_FILE:
        return data
    data = data[:MAX_FILE]
    return data[:data.rfind(b"\n") + 1]


def parse(data):
    """The names in the file's bytes: file order, the first spelling of each. A line
    that is not a name (blank, a comment, too long, with a control or format
    character) is skipped."""
    text = data.decode("utf-8", "replace")
    if text.startswith("\ufeff"):  # a BOM at the start of the file, and only there
        text = text[1:]
    names, seen = [], set()
    for line in text.splitlines():
        if line.lstrip().startswith("#"):
            continue
        try:
            name = normalise(line.replace("\t", " "))
        except InvalidName:  # blank, too long, or not a name
            continue
        if fold(name) not in seen:
            seen.add(fold(name))
            names.append(name)
    return names


class Projects:
    def __init__(self, path, max_entries=500):
        self.path = path
        self.max_entries = max_entries
        self._lock = threading.Lock()
        self._stamp = None   # (mtime_ns, size, inode, device) of what _names was read from
        self._names = []

    def list(self):
        """The list, read again only when the file changed. OSError when it cannot be read."""
        with self._lock:
            try:
                info = os.stat(self.path)
            except FileNotFoundError:
                self._stamp, self._names = None, []
                return []
            stamp = (info.st_mtime_ns, info.st_size, info.st_ino, info.st_dev)
            if stamp != self._stamp:
                with open(self.path, "rb") as f:
                    self._names = parse(readable(f.read(MAX_FILE + 1)))
                self._stamp = stamp
            return list(self._names)

    def add(self, name):
        """Add a name. Return (the list, whether a line was written).
        InvalidName, TooMany (max_entries names), or OSError when the file cannot be
        read or written (TooBig when it is over MAX_FILE)."""
        name = normalise(name)
        with self._lock:
            folder = os.path.dirname(self.path)
            if folder:
                os.makedirs(folder, mode=0o700, exist_ok=True)
            fd = os.open(self.path, os.O_RDWR | os.O_APPEND | os.O_CREAT, 0o600)
            try:
                # Another process that appends takes the same lock; an editor does not,
                # which is why the line goes out in one write at the end of the file.
                fcntl.flock(fd, fcntl.LOCK_EX)
                data = b""
                while len(data) <= MAX_FILE:
                    part = os.read(fd, MAX_FILE + 1 - len(data))
                    if not part:
                        break
                    data += part
                names = parse(readable(data))
                if fold(name) in {fold(n) for n in names}:
                    return names, False
                if len(data) > MAX_FILE:
                    raise TooBig()
                if len(names) >= self.max_entries:
                    raise TooMany()
                line = name.encode("utf-8") + b"\n"
                if data and not data.endswith(b"\n"):
                    line = b"\n" + line
                os.write(fd, line)
                self._stamp = None  # read again on the next list
                return names + [name], True
            finally:
                os.close(fd)
