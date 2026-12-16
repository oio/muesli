"""Per-key limits and the per-address limit on wrong keys, all in memory (a restart forgets them).

Every method that refuses returns the seconds to wait (a whole number, at
least 1) and 0 when the request may go on.
"""

import collections
import hashlib
import hmac
import ipaddress
import math
import secrets
import threading
import time

SHARED = "shared"  # the one bucket of requests whose client address is not known
MAX_WRONG_KEYS = 32  # per address: the highest limit FailureLimiter takes
SWEEP_EVERY = 60.0   # seconds between full sweeps of expired addresses


class RateLimiter:
    """Token bucket per key: `burst` requests at once, `per_minute` sustained."""

    def __init__(self, per_minute, burst, clock=time.monotonic):
        self.rate = per_minute / 60.0
        self.burst = float(burst)
        self.clock = clock
        self._lock = threading.Lock()
        self._buckets = {}  # key -> (tokens, time of that count)

    def take(self, key):
        with self._lock:
            now = self.clock()
            tokens, at = self._buckets.get(key, (self.burst, now))
            tokens = min(self.burst, tokens + (now - at) * self.rate)
            if tokens >= 1:
                self._buckets[key] = (tokens - 1, now)
                return 0
            self._buckets[key] = (tokens, now)
            return max(1, math.ceil((1 - tokens) / self.rate))


class AudioCap:
    """At most `max_seconds` of audio per key in any `window` seconds."""

    def __init__(self, max_seconds, window=86400, clock=time.monotonic):
        self.max_seconds = max_seconds
        self.window = window
        self.clock = clock
        self._lock = threading.Lock()
        self._used = collections.defaultdict(collections.deque)  # key -> (time, seconds)

    def check(self, key):
        with self._lock:
            now = self.clock()
            used = self._used[key]
            while used and used[0][0] <= now - self.window:
                used.popleft()
            total = sum(seconds for _, seconds in used)
            if total < self.max_seconds:
                return 0
            # Wait until enough of the oldest audio has left the window.
            for at, seconds in used:
                total -= seconds
                if total < self.max_seconds:
                    return max(1, math.ceil(at + self.window - now))
            return self.window

    def add(self, key, seconds):
        with self._lock:
            self._used[key].append((self.clock(), seconds))


class InFlight:
    """At most `limit` requests of one key being worked on at the same time."""

    def __init__(self, limit):
        self.limit = limit
        self._lock = threading.Lock()
        self._count = collections.Counter()

    def enter(self, key):
        with self._lock:
            if self._count[key] >= self.limit:
                return False
            self._count[key] += 1
            return True

    def leave(self, key):
        with self._lock:
            self._count[key] -= 1
            if self._count[key] <= 0:
                del self._count[key]


def client_address(peer, forwarded):
    """The address wrong keys are counted against. `peer` is the TCP peer, `forwarded`
    the values of the CF-Connecting-IP headers. The header is believed only from a
    loopback peer (the tunnel on this machine). An IPv6 client is its /64: one
    connection usually has that whole network to choose addresses from."""
    try:
        if not ipaddress.ip_address(peer).is_loopback:
            forwarded = [peer]
        if len(forwarded) != 1:
            return SHARED
        address = ipaddress.ip_address(forwarded[0].strip())
    except ValueError:
        return SHARED
    if address.version == 6:
        if address.ipv4_mapped:
            return str(address.ipv4_mapped)
        return str(ipaddress.ip_network((int(address) >> 64 << 64, 64)))
    return str(address)


class FailureLimiter:
    """An address that presents `limit` different wrong keys within `window` seconds
    (at most MAX_WRONG_KEYS) is blocked for `block` seconds. The same wrong key again
    counts once; no key is one such value. At most `tracked` addresses are remembered;
    the one that failed longest ago is dropped first."""

    def __init__(self, limit, window, block, tracked, clock=time.monotonic):
        self.limit = min(limit, MAX_WRONG_KEYS)
        self.window, self.block, self.tracked = window, block, tracked
        self.clock = clock
        self._lock = threading.Lock()
        self._salt = secrets.token_bytes(32)
        self._swept = clock()
        # address -> ({hash of a wrong key: when last seen}, end of its block or 0),
        # oldest failure first
        self._entries = collections.OrderedDict()

    def __len__(self):
        with self._lock:
            return len(self._entries)

    def _hash(self, value):
        return hmac.new(self._salt, value.encode(), hashlib.sha256).hexdigest()

    def tag(self, address):
        """A short name of an address for the log. Salted anew at every start: a
        plain hash of an IPv4 address can be reversed by trying them all."""
        return self._hash(address)[:12]

    def blocked(self, address):
        """Seconds left of the address's block, or 0."""
        with self._lock:
            now = self.clock()
            entry = self._entries.get(address)
            if entry is None or not entry[1]:
                return 0
            if entry[1] <= now:
                del self._entries[address]
                return 0
            return max(1, math.ceil(entry[1] - now))

    def fail(self, address, presented):
        """Count the wrong key `presented`. True when this one starts a block."""
        wrong = self._hash(presented)[:16]
        with self._lock:
            now = self.clock()
            if now - self._swept >= SWEEP_EVERY:
                self._sweep(now)
            seen, until = self._entries.get(address, ({}, 0))
            if until > now:  # requests that were already on their way: nothing changes
                return False
            seen = {key: at for key, at in seen.items() if at > now - self.window}
            seen[wrong] = now
            starts = len(seen) >= self.limit
            self._entries[address] = ({}, now + self.block) if starts else (seen, 0)
            self._entries.move_to_end(address)
            while len(self._entries) > self.tracked:
                self._entries.popitem(last=False)
            return starts

    def clear(self, address):
        """A right key: forget the address's failures. A block stays."""
        with self._lock:
            entry = self._entries.get(address)
            if entry is not None and entry[1] <= self.clock():
                del self._entries[address]

    def _sweep(self, now):
        """Drop every expired entry. Blocks and counts last differently long, so the
        expired ones are not all at the front."""
        self._swept = now
        expired = [address for address, (seen, until) in self._entries.items()
                   if (until <= now if until else max(seen.values()) <= now - self.window)]
        for address in expired:
            del self._entries[address]
