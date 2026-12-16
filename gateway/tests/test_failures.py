import json
import unittest

from muesli_gateway import keys, limits
from tests.helpers import Clock, make_wav
from tests.test_server import ServerCase

A, B = "203.0.113.5", "198.51.100.7"


class ClientAddressTest(unittest.TestCase):
    def test_header_is_believed_only_from_loopback(self):
        self.assertEqual(limits.client_address("127.0.0.1", [A]), A)
        self.assertEqual(limits.client_address("::1", [A]), A)
        self.assertEqual(limits.client_address(B, [A]), B)

    def test_no_usable_header_is_the_shared_bucket(self):
        for values in ([], [""], ["nonsense"], [A + ", " + B], [A, B]):
            self.assertEqual(limits.client_address("127.0.0.1", values), limits.SHARED, values)

    def test_ipv6_is_counted_by_its_64(self):
        one = limits.client_address("127.0.0.1", ["2001:db8:1:2::1"])
        self.assertEqual(one, limits.client_address("127.0.0.1", ["2001:db8:1:2:ffff::9"]))
        self.assertNotEqual(one, limits.client_address("127.0.0.1", ["2001:db8:1:3::1"]))
        self.assertEqual(limits.client_address("127.0.0.1", ["::ffff:" + A]), A)


class FailureLimiterTest(unittest.TestCase):
    def setUp(self):
        self.clock = Clock()
        self.limiter = limits.FailureLimiter(3, 100, 50, 4, self.clock)

    def fail(self, address=A):
        """A wrong key not presented before."""
        self.tried = getattr(self, "tried", 0) + 1
        return self.limiter.fail(address, "wrong-%d" % self.tried)

    def test_threshold_and_block_expiry(self):
        self.assertEqual([self.fail() for _ in range(2)], [False, False])
        self.assertEqual(self.limiter.blocked(A), 0)
        self.assertTrue(self.fail())
        self.assertEqual(self.limiter.blocked(A), 50)
        self.assertEqual(self.limiter.blocked(B), 0)
        self.clock.now += 49
        self.assertFalse(self.fail())  # does not lengthen the block
        self.assertEqual(self.limiter.blocked(A), 1)
        self.clock.now += 1
        self.assertEqual(self.limiter.blocked(A), 0)
        self.assertFalse(self.fail())  # counting starts over

    def test_the_same_wrong_key_counts_once(self):
        for _ in range(20):
            self.assertFalse(self.limiter.fail(A, "typo"))
        self.assertFalse(self.limiter.fail(A, ""))
        self.assertTrue(self.limiter.fail(A, "another"))

    def test_the_limit_is_at_most_32(self):
        self.assertEqual(limits.FailureLimiter(1000, 100, 50, 4, self.clock).limit, 32)

    def test_failures_leave_the_window(self):
        self.fail()
        self.clock.now += 60
        self.fail()
        self.clock.now += 40  # the first one is now 100 s old
        self.assertFalse(self.fail())
        self.assertTrue(self.fail())

    def test_clear_forgets_a_count_but_not_a_block(self):
        self.fail()
        self.limiter.clear(A)
        self.assertEqual(len(self.limiter), 0)
        for _ in range(3):
            self.fail()
        self.limiter.clear(A)
        self.assertGreater(self.limiter.blocked(A), 0)

    def test_memory_is_capped_and_the_oldest_goes_first(self):
        for _ in range(3):
            self.fail()
        for n in range(20):
            self.fail("192.0.2.%d" % n)
            self.assertLessEqual(len(self.limiter), 4)
        self.assertEqual(self.limiter.blocked(A), 0)

    def test_the_sweep_drops_expired_entries_behind_a_live_one(self):
        limiter = limits.FailureLimiter(2, 100, 500, 10, self.clock)
        limiter.fail(A, "one")
        limiter.fail(A, "two")  # blocked for 500 s, at the front
        limiter.fail(B, "one")
        self.clock.now += 100
        limiter.fail("192.0.2.1", "one")
        self.assertEqual(len(limiter), 2)  # B is gone


class GatewayBlockTest(ServerCase):
    def get(self, gateway, address=A, key="own", path="/v1/health"):
        headers = {"CF-Connecting-IP": address} if address else {}
        return gateway.request("GET", path, key=key, headers=headers)

    def fail(self, gateway, times, address=A):
        """Statuses of `times` requests, each with a wrong key of its own."""
        return [self.get(gateway, address, key=keys.new_key()[1])[0] for _ in range(times)]

    def test_defaults(self):
        config = self.start().httpd.gateway.config
        self.assertEqual((config.failure_limit, config.failure_window, config.failure_block,
                          config.failure_tracked), (10, 600.0, 900.0, 10000))

    def test_ten_different_wrong_keys_block_until_the_block_ends(self):
        gateway = self.start()
        self.assertEqual(self.fail(gateway, 10), [401] * 10)
        for key in ("nonsense", None):
            for path in ("/v1/health", "/v1/refine/jobs/x"):
                result = self.get(gateway, key=key, path=path)
                self.error(result, 429, "too_many_failures")
                self.assertEqual(result[1]["Retry-After"], "900")
        self.assertEqual(self.get(gateway, B, key="nonsense")[0], 401)
        gateway.clock.now += 900
        self.assertEqual(self.get(gateway, key="nonsense")[0], 401)

    def test_a_right_key_passes_while_the_address_is_blocked(self):
        gateway = self.start()
        self.fail(gateway, 10)
        self.assertEqual(self.get(gateway)[0], 200)
        result = gateway.request("POST", "/v1/transcribe", body=make_wav(0.1),
                                 headers={"CF-Connecting-IP": A, "Content-Type": "audio/wav"})
        self.assertEqual(result[0], 200, result[2])
        self.assertEqual(self.fail(gateway, 1), [429])  # and does not lift the block

    def test_the_same_wrong_key_twenty_times_does_not_block(self):
        gateway = self.start()
        self.assertEqual([self.get(gateway, key="nonsense")[0] for _ in range(20)], [401] * 20)

    def test_a_right_key_clears_the_count_and_no_key_counts_once(self):
        gateway = self.start(failure_limit=3)
        self.assertEqual([self.get(gateway, key=None)[0] for _ in range(5)], [401] * 5)
        self.assertEqual(self.fail(gateway, 1), [401])
        self.assertEqual(self.get(gateway)[0], 200)
        self.assertEqual(self.fail(gateway, 4), [401, 401, 401, 429])

    def test_without_the_header_there_is_one_shared_bucket(self):
        gateway = self.start(failure_limit=2)
        self.assertEqual(self.fail(gateway, 1, address=None), [401])
        self.assertEqual(self.fail(gateway, 1, address="not an address"), [401])
        self.assertEqual(self.fail(gateway, 1, address=None), [429])
        self.assertEqual(self.fail(gateway, 1), [401])

    def test_download_routes_are_not_counted_or_blocked(self):
        gateway = self.start(failure_limit=1)
        for path in ("/appcast.xml", "/download/latest"):
            self.assertEqual(self.get(gateway, key="nonsense", path=path)[0], 404)  # no release_dir
        self.assertEqual(len(gateway.httpd.gateway.failures), 0)
        self.fail(gateway, 1)
        for path in ("/appcast.xml", "/download/latest"):
            self.assertEqual(self.get(gateway, key="nonsense", path=path)[0], 404)

    def test_a_blocked_upload_is_answered(self):
        gateway = self.start(failure_limit=1)
        self.fail(gateway, 1)
        result = gateway.request("POST", "/v1/transcribe", body=make_wav(0.1),
                                 key="nonsense",
                                 headers={"CF-Connecting-IP": A, "Content-Type": "audio/wav"})
        self.error(result, 429, "too_many_failures")
        self.assertEqual(self.fake.requests, [])

    def test_one_log_line_per_block_without_address_or_key(self):
        gateway = self.start(failure_limit=2)
        wrong = keys.new_key()[1]
        self.get(gateway, key=wrong)
        self.fail(gateway, 4)
        events = [line for line in gateway.logs if line.get("event") == "blocked"]
        self.assertEqual(len(events), 1)
        self.assertEqual(set(events[0]), {"event", "client", "seconds"})
        self.assertRegex(events[0]["client"], "^[0-9a-f]{12}$")
        written = json.dumps(gateway.logs)
        self.assertNotIn(A, written)
        self.assertNotIn(wrong.split("_", 2)[2], written)


if __name__ == "__main__":
    unittest.main()
