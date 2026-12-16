"""API keys: the store (hashes only) and the `muesli-keys` command.

A key looks like `msl_<id>_<secret>`: the id (8 hex characters) is public and
is what the logs show; the secret is 32 random bytes. The store keeps only the
SHA-256 of the whole key, with the name, the creation time and the revocation
time. The key itself is printed once by `add` and exists nowhere else here.
SHA-256 without salt or stretching is enough: the secret is 256 random bits,
not a password.
"""

import argparse
import contextlib
import datetime
import fcntl
import hashlib
import hmac
import json
import os
import re
import secrets
import stat
import sys
import threading

DEFAULT_STORE = "~/.secrets/muesli-keys.json"
NAME = re.compile(r"^[a-z0-9][a-z0-9._-]{0,31}$")
KEY = re.compile(r"^msl_([0-9a-f]{8})_[A-Za-z0-9_-]{20,100}$")
# Compared against when the id is unknown, so that an unknown key costs the
# same work as a known one.
NO_HASH = hashlib.sha256(b"no such key").hexdigest()


class StoreError(Exception):
    pass


def hash_key(key):
    return hashlib.sha256(key.encode("utf-8", "replace")).hexdigest()


def new_key(taken=()):
    while True:
        key_id = secrets.token_hex(4)
        if key_id not in taken:
            return key_id, "msl_%s_%s" % (key_id, secrets.token_urlsafe(32))


def now():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def read_store(path):
    """Return the list of key records. A missing file is an empty store."""
    try:
        fd = os.open(path, os.O_RDONLY)
    except FileNotFoundError:
        return []
    except OSError as e:
        raise StoreError("cannot open the key store: %s" % e.strerror)
    with os.fdopen(fd, "rb") as f:
        mode = stat.S_IMODE(os.fstat(f.fileno()).st_mode)
        if mode & 0o077:
            raise StoreError("the key store must be chmod 600 (it is %o)" % mode)
        try:
            data = json.loads(f.read().decode("utf-8"))
            records = data["keys"]
            for r in records:
                if not (isinstance(r["id"], str) and isinstance(r["hash"], str)
                        and isinstance(r["name"], str)):
                    raise ValueError("bad record")
                r.setdefault("revoked", None)
            if len({r["id"] for r in records}) != len(records):
                raise ValueError("duplicate id")
        except (ValueError, KeyError, TypeError, AttributeError):
            raise StoreError("the key store is not valid")
    return records


def write_store(path, records):
    folder = os.path.dirname(path) or "."
    os.makedirs(folder, mode=0o700, exist_ok=True)
    temp = "%s.tmp.%d" % (path, os.getpid())
    fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        with os.fdopen(fd, "w") as f:
            json.dump({"version": 1, "keys": records}, f, indent=1)
            f.write("\n")
            f.flush()
            os.fsync(f.fileno())
        os.replace(temp, path)
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(temp)
        raise


@contextlib.contextmanager
def locked(path):
    """One writer at a time (two `muesli-keys` runs must not lose a key)."""
    folder = os.path.dirname(path) or "."
    os.makedirs(folder, mode=0o700, exist_ok=True)
    fd = os.open(path + ".lock", os.O_WRONLY | os.O_CREAT, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


def add(path, name):
    """Create a key for `name`; return (id, key). The key is not stored."""
    if not NAME.match(name):
        raise StoreError("a name is 1 to 32 of a-z 0-9 . _ - and starts with a letter or digit")
    with locked(path):
        records = read_store(path)
        if any(r["name"] == name and not r["revoked"] for r in records):
            raise StoreError("%s already has a key; revoke it first" % name)
        key_id, key = new_key({r["id"] for r in records})
        records.append({"id": key_id, "name": name, "hash": hash_key(key),
                        "created": now(), "revoked": None})
        write_store(path, records)
    return key_id, key


def revoke(path, name):
    """Revoke the active key of `name`; return the ids revoked."""
    with locked(path):
        records = read_store(path)
        hit = [r for r in records if r["name"] == name and not r["revoked"]]
        if not hit:
            raise StoreError("%s has no active key" % name)
        for r in hit:
            r["revoked"] = now()
        write_store(path, records)
    return [r["id"] for r in hit]


class KeyStore:
    """What the gateway uses: checks a presented key against the store.

    The file is looked at on every check and read again when it changed, so
    a revocation takes effect on the next request, without a restart. A store
    that cannot be read or is not valid lets nobody in.
    """

    def __init__(self, path, on_error=None):
        self.path = path
        self.on_error = on_error or (lambda message: None)
        self._lock = threading.Lock()
        self._seen = None
        self._active = {}

    def _signature(self):
        try:
            s = os.stat(self.path)
            return (s.st_mtime_ns, s.st_size, s.st_ino, s.st_mode)
        except OSError:
            return ()

    def _refresh(self):
        signature = self._signature()
        if signature == self._seen:
            return
        try:
            records = read_store(self.path)
            self._active = {r["id"]: r["hash"] for r in records if not r["revoked"]}
        except StoreError as e:
            self._active = {}
            self.on_error(str(e))
        self._seen = signature

    def verify(self, presented):
        """Return the key id when `presented` is an active key, else None."""
        if not isinstance(presented, str):
            presented = ""
        with self._lock:
            self._refresh()
            active = self._active
        match = KEY.match(presented)
        expected = active.get(match.group(1)) if match else None
        same = hmac.compare_digest(hash_key(presented), expected or NO_HASH)
        return match.group(1) if (same and expected) else None


def main(argv=None):
    parser = argparse.ArgumentParser(
        prog="muesli-keys", allow_abbrev=False,
        description="API keys of the muesli gateway. The store holds hashes only.")
    parser.add_argument("--store", default=os.environ.get("MUESLI_KEYS_FILE") or DEFAULT_STORE,
                        help="key store file (default: %s)" % DEFAULT_STORE)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("add", help="create a key; it is printed once").add_argument("name")
    commands.add_parser("revoke", help="revoke a person's key").add_argument("name")
    commands.add_parser("list", help="list keys (never the keys themselves)")
    args = parser.parse_args(argv)
    path = os.path.expanduser(args.store)
    try:
        if args.command == "add":
            key_id, key = add(path, args.name)
            print("key %s for %s; shown once, not stored:" % (key_id, args.name), file=sys.stderr)
            print(key)
        elif args.command == "revoke":
            for key_id in revoke(path, args.name):
                print("revoked %s (%s)" % (key_id, args.name))
        else:
            for r in read_store(path):
                status = "revoked %s" % r["revoked"] if r["revoked"] else "active"
                print("%s  %-32s  created %s  %s" % (r["id"], r["name"], r.get("created", "?"), status))
    except StoreError as e:
        print("muesli-keys: %s" % e, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
