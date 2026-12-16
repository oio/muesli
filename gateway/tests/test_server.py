import json
import socket
import threading
import time
import unittest

from muesli_gateway import keys
from tests.helpers import FakeUpstream, RunningGateway, free_port, make_wav


class ServerCase(unittest.TestCase):
    mode = "ok"

    def start(self, mode=None, upstream_url=None, **settings):
        if upstream_url is None:
            self.fake = FakeUpstream(mode or self.mode)
            self.addCleanup(self.fake.close)
            upstream_url = self.fake.url
        gateway = RunningGateway(upstream_url, **settings)
        self.addCleanup(gateway.close)
        return gateway

    def error(self, result, status, code):
        self.assertEqual(result[0], status, result[2])
        self.assertEqual(json.loads(result[2]), {"error": code})
        self.assertEqual(result[1]["Content-Type"], "application/json")


class AuthTest(ServerCase):
    def test_missing_unknown_and_revoked_keys_get_the_same_401(self):
        gateway = self.start(failure_limit=100)  # the block: test_failures
        _, unknown = keys.new_key()
        _, revoked = keys.add(gateway.store, "gone")
        keys.revoke(gateway.store, "gone")
        answers = []
        for key in (None, "", "nonsense", unknown, revoked, gateway.key[:-2]):
            for method, path in (("GET", "/v1/health"), ("POST", "/v1/transcribe")):
                result = gateway.request(method, path, key=key, body=make_wav(0.1) if method == "POST" else None,
                                         headers={"Content-Type": "audio/wav"})
                self.error(result, 401, "unauthorized")
                answers.append(result[2])
        self.assertEqual(len(set(answers)), 1)
        self.assertEqual(self.fake.requests, [])

    def test_other_schemes_are_refused(self):
        gateway = self.start()
        result = gateway.request("GET", "/v1/health", key=None, headers={"Authorization": "Basic " + gateway.key})
        self.error(result, 401, "unauthorized")
        result = gateway.request("GET", "/v1/health?key=" + gateway.key, key=None)
        self.error(result, 401, "unauthorized")

    def test_revoking_takes_effect_on_the_running_gateway(self):
        gateway = self.start()
        self.assertEqual(gateway.request("GET", "/v1/health")[0], 200)
        keys.revoke(gateway.store, "tester")
        self.error(gateway.request("GET", "/v1/health"), 401, "unauthorized")

    def test_unknown_paths_and_wrong_methods(self):
        gateway = self.start()
        self.error(gateway.request("GET", "/"), 404, "not_found")
        self.error(gateway.request("GET", "/v1/audio/transcriptions"), 404, "not_found")
        self.error(gateway.request("GET", "/v1/transcribe"), 405, "method_not_allowed")
        self.error(gateway.request("POST", "/v1/health", body=b""), 405, "method_not_allowed")
        self.error(gateway.request("DELETE", "/v1/health"), 405, "method_not_allowed")


class HealthTest(ServerCase):
    def test_up(self):
        status, _, body = self.start().request("GET", "/v1/health")
        self.assertEqual((status, json.loads(body)), (200, {"ok": True, "upstream": "up"}))

    def test_down_when_nothing_listens_and_when_the_connection_is_dropped(self):
        for gateway in (self.start(upstream_url="http://127.0.0.1:%d" % free_port()), self.start("drop")):
            status, _, body = gateway.request("GET", "/v1/health")
            self.assertEqual((status, json.loads(body)), (200, {"ok": True, "upstream": "down"}))

    def test_health_has_its_own_rate_limit(self):
        gateway = self.start(health_burst=2, health_per_minute=6)
        self.assertEqual([gateway.request("GET", "/v1/health")[0] for _ in range(3)], [200, 200, 429])
        self.assertEqual(gateway.transcribe(make_wav(0.1))[0], 200)


class TranscribeTest(ServerCase):
    def test_round_trip_answers_the_contract_s_shape(self):
        gateway = self.start()
        status, headers, body = gateway.transcribe(make_wav(5.2))
        self.assertEqual(status, 200, body)
        text = "Hello from the Musley Gateway Test, this is the second sentence, spoken on Claudia."
        self.assertEqual(json.loads(body), {
            "text": text, "sentences": [{"text": text, "start": 0.0, "end": 5.2}],
            "duration": 5.2, "model": "parakeet-tdt-0.6b-v3"})
        self.assertEqual(headers["Cache-Control"], "no-store")
        self.assertNotIn("Python", headers.get("Server", ""))
        _, path, sent = self.fake.requests[0]
        self.assertEqual(path, "/v1/audio/transcriptions")
        self.assertIn(make_wav(5.2), sent)
        self.assertIn(b"mlx-community/parakeet-tdt-0.6b-v3", sent)
        self.assertNotIn(b"language", sent)

    def test_language_hint_is_passed_on_and_auto_is_not(self):
        gateway = self.start()
        self.assertEqual(gateway.transcribe(make_wav(0.1), path="/v1/transcribe?language=it")[0], 200)
        self.assertIn(b'name="language"\r\n\r\nit\r\n', self.fake.requests[0][2])
        self.assertEqual(gateway.transcribe(make_wav(0.1), path="/v1/transcribe?language=auto")[0], 200)
        self.assertNotIn(b"language", self.fake.requests[1][2])
        result = gateway.transcribe(make_wav(0.1), path="/v1/transcribe?language=it%0d%0ax")
        self.error(result, 400, "bad_request")
        self.assertEqual(len(self.fake.requests), 2)

    def test_long_audio_goes_in_pieces_and_times_are_from_the_start_of_the_upload(self):
        gateway = self.start(piece_seconds=1.0)
        status, _, body = gateway.transcribe(make_wav(2.5))
        self.assertEqual(status, 200)
        answer = json.loads(body)
        self.assertEqual(len(self.fake.requests), 3)
        self.assertEqual([(s["start"], s["end"]) for s in answer["sentences"]],
                         [(0.0, 5.2), (1.0, 6.2), (2.0, 7.2)])
        self.assertEqual(answer["text"].count("Hello"), 3)
        self.assertEqual(answer["duration"], 2.5)

    def test_a_wav_without_samples_is_empty_text_and_upstream_is_not_asked(self):
        gateway = self.start()
        status, _, body = gateway.transcribe(make_wav(0))
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body), {"text": "", "sentences": [], "duration": 0.0,
                                            "model": "parakeet-tdt-0.6b-v3"})
        self.assertEqual(self.fake.requests, [])

    def test_body_over_the_limit_is_413_too_large_before_it_is_read(self):
        gateway = self.start(max_body=1000)
        self.error(gateway.transcribe(make_wav(1)), 413, "too_large")
        # Refused on the Content-Length alone, with no body sent at all.
        with socket.create_connection(("127.0.0.1", gateway.port), timeout=5) as s:
            s.sendall(("POST /v1/transcribe HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer %s\r\n"
                       "Content-Type: audio/wav\r\nContent-Length: 99999999999\r\n"
                       "Expect: 100-continue\r\n\r\n" % gateway.key).encode())
            answer = s.recv(4096)
        self.assertTrue(answer.startswith(b"HTTP/1.1 413 "), answer)
        self.assertEqual(self.fake.requests, [])

    def test_expect_100_continue_is_answered_only_for_an_accepted_upload(self):
        gateway = self.start()
        body = make_wav(0.1)
        head = ("POST /v1/transcribe HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer %s\r\n"
                "Content-Type: audio/wav\r\nContent-Length: %d\r\nExpect: 100-continue\r\n\r\n")
        with socket.create_connection(("127.0.0.1", gateway.port), timeout=5) as s:
            s.sendall((head % (gateway.key, len(body))).encode())
            self.assertEqual(s.recv(4096), b"HTTP/1.1 100 Continue\r\n\r\n")
            s.sendall(body)
            answer = b""
            while b'"model"' not in answer:
                answer += s.recv(4096)
        self.assertTrue(answer.startswith(b"HTTP/1.1 200 "), answer)
        with socket.create_connection(("127.0.0.1", gateway.port), timeout=5) as s:
            s.sendall((head % ("wrong", len(body))).encode())
            self.assertTrue(s.recv(4096).startswith(b"HTTP/1.1 401 "))

    def test_audio_over_the_limit_is_413_too_long(self):
        gateway = self.start(max_audio=2.0)
        self.assertEqual(gateway.transcribe(make_wav(2.0))[0], 200)
        self.error(gateway.transcribe(make_wav(2.1)), 413, "too_long")
        self.assertEqual(len(self.fake.requests), 1)

    def test_the_contract_s_limits_are_the_defaults(self):
        config = self.start().httpd.gateway.config
        self.assertEqual((config.max_body, config.max_audio), (25 * 1024 * 1024, 600.0))
        self.assertLessEqual(config.piece_seconds, 300)

    def test_wrong_content_type_and_bad_audio_are_415(self):
        gateway = self.start()
        good = make_wav(0.1)
        self.error(gateway.transcribe(good, content_type="audio/mpeg"), 415, "unsupported_audio")
        self.error(gateway.transcribe(good, content_type="multipart/form-data"), 415, "unsupported_audio")
        self.error(gateway.request("POST", "/v1/transcribe", body=good), 415, "unsupported_audio")
        for body in (b"", b"not audio", make_wav(0.1, rate=44100), make_wav(0.1, channels=2),
                     make_wav(0.1, width=1), good[:30]):
            self.error(gateway.transcribe(body), 415, "unsupported_audio")
        self.assertEqual(self.fake.requests, [])

    def test_a_body_without_a_length_is_411(self):
        gateway = self.start()
        result = gateway.request("POST", "/v1/transcribe", body=iter([make_wav(0.1)]),
                                 headers={"Content-Type": "audio/wav"})  # chunked
        self.error(result, 411, "length_required")

    def test_a_body_shorter_than_declared_is_400(self):
        gateway = self.start(socket_timeout=1.0)
        with socket.create_connection(("127.0.0.1", gateway.port), timeout=5) as s:
            s.sendall(("POST /v1/transcribe HTTP/1.1\r\nAuthorization: Bearer %s\r\n"
                       "Content-Type: audio/wav\r\nContent-Length: 5000\r\n\r\nRIFF" % gateway.key).encode())
            s.shutdown(socket.SHUT_WR)
            self.assertTrue(s.recv(4096).startswith(b"HTTP/1.1 400 "))

    def test_a_stalled_upload_is_408(self):
        gateway = self.start(socket_timeout=0.3)
        with socket.create_connection(("127.0.0.1", gateway.port), timeout=5) as s:
            s.sendall(("POST /v1/transcribe HTTP/1.1\r\nAuthorization: Bearer %s\r\n"
                       "Content-Type: audio/wav\r\nContent-Length: 5000\r\n\r\nRIFF" % gateway.key).encode())
            self.assertTrue(s.recv(4096).startswith(b"HTTP/1.1 408 "))


class RateLimitTest(ServerCase):
    def test_429_with_retry_after_then_allowed_again_and_per_key(self):
        gateway = self.start(rate_burst=2, rate_per_minute=6)
        wav = make_wav(0.1)
        self.assertEqual([gateway.transcribe(wav)[0] for _ in range(2)], [200, 200])
        result = gateway.transcribe(wav)
        self.error(result, 429, "rate_limited")
        self.assertEqual(result[1]["Retry-After"], "10")
        _, other = keys.add(gateway.store, "other")
        self.assertEqual(gateway.transcribe(wav, key=other)[0], 200)
        gateway.clock.now += 10
        self.assertEqual(gateway.transcribe(wav)[0], 200)
        self.assertEqual(len(self.fake.requests), 4)

    def test_daily_audio_cap(self):
        gateway = self.start(daily_audio=1.5)
        wav = make_wav(1.0)
        self.assertEqual([gateway.transcribe(wav)[0] for _ in range(2)], [200, 200])
        result = gateway.transcribe(wav)
        self.error(result, 429, "rate_limited")
        self.assertEqual(result[1]["Retry-After"], "86400")
        gateway.clock.now += 86400
        self.assertEqual(gateway.transcribe(wav)[0], 200)

    def test_one_key_cannot_hold_more_than_its_share_of_requests_in_work(self):
        gateway = self.start("hang", key_concurrency=1, upstream_timeout=3.0)
        wav = make_wav(0.1)
        first = []
        thread = threading.Thread(target=lambda: first.append(gateway.transcribe(wav)))
        thread.start()
        deadline = time.monotonic() + 5
        while not self.fake.requests and time.monotonic() < deadline:
            time.sleep(0.01)
        result = gateway.transcribe(wav)
        self.error(result, 429, "rate_limited")
        self.assertIn("Retry-After", result[1])
        self.fake.release.set()
        thread.join(10)

    def test_a_full_queue_is_503_with_retry_after(self):
        gateway = self.start("hang", concurrency=1, queue_wait=0.2, upstream_timeout=3.0)
        _, other = keys.add(gateway.store, "other")
        wav = make_wav(0.1)
        thread = threading.Thread(target=lambda: gateway.transcribe(wav))
        thread.start()
        deadline = time.monotonic() + 5
        while not self.fake.requests and time.monotonic() < deadline:
            time.sleep(0.01)
        result = gateway.transcribe(wav, key=other)
        self.error(result, 503, "upstream_unavailable")
        self.assertIn("Retry-After", result[1])
        self.fake.release.set()
        thread.join(10)


class UpstreamFailureTest(ServerCase):
    def test_nothing_listening_and_dropped_connections_are_503_with_retry_after(self):
        for gateway in (self.start(upstream_url="http://127.0.0.1:%d" % free_port()), self.start("drop")):
            result = gateway.transcribe(make_wav(0.1))
            self.error(result, 503, "upstream_unavailable")
            self.assertTrue(int(result[1]["Retry-After"]) > 0)

    def test_upstream_errors_and_timeouts_are_502_and_say_nothing_of_the_cause(self):
        for mode in ("http500", "error_line", "garbage", "hang"):
            gateway = self.start(mode, upstream_timeout=0.3)
            result = gateway.transcribe(make_wav(0.1))
            self.error(result, 502, "upstream_error")
            self.assertNotIn(b"boom", result[2])

    def test_failed_requests_do_not_count_against_the_daily_cap(self):
        gateway = self.start("http500", daily_audio=1.5)
        wav = make_wav(1.0)
        self.assertEqual([gateway.transcribe(wav)[0] for _ in range(3)], [502, 502, 502])


class LogTest(ServerCase):
    def test_logs_key_id_bytes_seconds_status_latency_and_nothing_private(self):
        gateway = self.start()
        wav = make_wav(1.0)
        gateway.transcribe(wav, path="/v1/transcribe?language=it")
        gateway.request("GET", "/v1/health?secret=" + gateway.key, key="msl_00000000_" + "a" * 43)
        ok, refused = gateway.logs
        self.assertEqual({k: ok[k] for k in ("key", "route", "status", "bytes", "audio_s")},
                         {"key": gateway.key_id, "route": "transcribe", "status": 200,
                          "bytes": len(wav), "audio_s": 1.0})
        self.assertIsInstance(ok["ms"], int)
        self.assertEqual((refused["key"], refused["status"]), ("-", 401))
        written = json.dumps(gateway.logs)
        secret = gateway.key.split("_", 2)[2]
        for private in (secret, "Hello", "Musley", "a" * 43, "secret="):
            self.assertNotIn(private, written)


if __name__ == "__main__":
    unittest.main()
