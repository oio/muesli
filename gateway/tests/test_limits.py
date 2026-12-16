import unittest

from muesli_gateway import limits
from tests.helpers import Clock


class RateLimiterTest(unittest.TestCase):
    def test_burst_then_refusal_with_the_wait_then_refill(self):
        clock = Clock()
        rate = limits.RateLimiter(per_minute=6, burst=3, clock=clock)
        self.assertEqual([rate.take("a") for _ in range(3)], [0, 0, 0])
        self.assertEqual(rate.take("a"), 10)  # one token every 10 s
        clock.now += 4
        self.assertEqual(rate.take("a"), 6)
        clock.now += 6
        self.assertEqual(rate.take("a"), 0)
        self.assertEqual(rate.take("a"), 10)

    def test_keys_do_not_share_a_bucket(self):
        clock = Clock()
        rate = limits.RateLimiter(per_minute=6, burst=1, clock=clock)
        self.assertEqual(rate.take("a"), 0)
        self.assertGreater(rate.take("a"), 0)
        self.assertEqual(rate.take("b"), 0)

    def test_the_bucket_never_holds_more_than_the_burst(self):
        clock = Clock()
        rate = limits.RateLimiter(per_minute=60, burst=2, clock=clock)
        clock.now += 3600
        self.assertEqual([rate.take("a") for _ in range(3)], [0, 0, 1])

    def test_refused_requests_do_not_push_the_wait_out(self):
        clock = Clock()
        rate = limits.RateLimiter(per_minute=6, burst=1, clock=clock)
        rate.take("a")
        for _ in range(50):
            rate.take("a")
        clock.now += 10
        self.assertEqual(rate.take("a"), 0)


class AudioCapTest(unittest.TestCase):
    def test_refuses_once_the_cap_is_reached_until_audio_leaves_the_window(self):
        clock = Clock()
        cap = limits.AudioCap(max_seconds=100, window=1000, clock=clock)
        self.assertEqual(cap.check("a"), 0)
        cap.add("a", 60)
        clock.now += 100
        cap.add("a", 60)
        self.assertEqual(cap.check("a"), 900)  # the first 60 s leave in 900 s
        self.assertEqual(cap.check("b"), 0)
        clock.now += 900
        self.assertEqual(cap.check("a"), 0)


class InFlightTest(unittest.TestCase):
    def test_limit_per_key(self):
        flight = limits.InFlight(2)
        self.assertTrue(flight.enter("a"))
        self.assertTrue(flight.enter("a"))
        self.assertFalse(flight.enter("a"))
        self.assertTrue(flight.enter("b"))
        flight.leave("a")
        self.assertTrue(flight.enter("a"))


if __name__ == "__main__":
    unittest.main()
