"""Per-key limits, all in memory (a restart forgets them).

Every method that refuses returns the seconds to wait (a whole number, at
least 1) and 0 when the request may go on.
"""

import collections
import math
import threading
import time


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
