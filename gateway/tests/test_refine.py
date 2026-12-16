"""Refine jobs (docs/gateway-api.md, v1.1) over real HTTP with a fake refine service."""

import gc
import json
import socket
import time
import unittest
import weakref

from muesli_gateway import keys, wav
from tests.helpers import FakeRefine, FakeUpstream, RunningGateway, make_wav

JOBS = "/v1/refine/jobs"


class RefineCase(unittest.TestCase):
    def start(self, mode="ok", refine_url=None, **settings):
        self.stt = FakeUpstream("ok")
        self.addCleanup(self.stt.close)
        if refine_url is None:
            self.fake = FakeRefine(mode)
            self.addCleanup(self.fake.close)
            refine_url = self.fake.url
        gateway = RunningGateway(self.stt.url, refine_url=refine_url, **settings)
        self.addCleanup(gateway.close)
        self.gateway = gateway
        return gateway

    def submit(self, body=None, path=JOBS, content_type="audio/wav", **kwargs):
        return self.gateway.request("POST", path, body=make_wav(1.0) if body is None else body,
                                    headers={"Content-Type": content_type}, **kwargs)

    def accepted(self, **kwargs):
        status, headers, body = self.submit(**kwargs)
        self.assertEqual(status, 202, body)
        return json.loads(body)["job"]

    def poll(self, job, **kwargs):
        status, headers, body = self.gateway.request("GET", "%s/%s" % (JOBS, job), **kwargs)
        return status, headers, json.loads(body)

    def wait(self, job, *statuses, **kwargs):
        """Poll until the job has one of the statuses (done/failed by default)."""
        statuses = statuses or ("done", "failed")
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            status, headers, body = self.poll(job, **kwargs)
            self.assertEqual(status, 200, body)
            if body["status"] in statuses:
                return headers, body
            time.sleep(0.02)
        self.fail("job stayed %s" % body["status"])

    def settled(self, job):
        """Wait until the job has finished without fetching its result."""
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            if self.gateway.httpd.gateway.jobs.finished(job):
                return
            time.sleep(0.02)
        self.fail("job did not finish")

    def error(self, result, status, code):
        self.assertEqual(result[0], status, result[2])
        body = result[2] if isinstance(result[2], dict) else json.loads(result[2])
        self.assertEqual(body, {"error": code})


class SubmitAndFetchTest(RefineCase):
    def test_a_job_is_accepted_then_done_with_the_contract_shape(self):
        self.start()
        status, headers, body = self.submit()
        self.assertEqual(status, 202)
        body = json.loads(body)
        self.assertEqual(set(body), {"job", "status"})
        self.assertEqual(body["status"], "queued")
        self.assertGreaterEqual(int(headers["Retry-After"]), 1)
        _, done = self.wait(body["job"])
        self.assertEqual(done, {
            "status": "done", "model": "nemotron-3.5-transcribe-30b-a4b-nvfp4",
            "text": "Hello, world",
            "words": [{"start": 0.48, "end": 0.71, "text": "Hello,", "speaker": "0"},
                      {"start": 0.8, "end": 1.2, "text": "world", "speaker": "300/1"}],
            "skipped": [{"start": 600.0, "end": 900.0, "reason": "loop"}]})

    def test_upstream_gets_samples_the_gateway_wrote_and_the_language(self):
        self.start()
        upload = make_wav(1.0)[:-2] + b"\x01\x02" + b"LIST\x04\x00\x00\x00junk"
        self.wait(self.accepted(body=upload, path=JOBS + "?language=it"))
        method, path, body = [r for r in self.fake.requests if r[0] == "POST"][0]
        self.assertEqual(path, "/v1/refine?language=it")
        self.assertNotIn(b"junk", body)
        self.assertEqual(wav.read_samples(body)[-2:], b"\x01\x02")
        self.assertEqual(self.stt.requests, [])  # Parakeet's server is not involved

    def test_no_samples_is_done_and_empty_without_asking_upstream(self):
        self.start()
        _, done = self.wait(self.accepted(body=make_wav(0)))
        self.assertEqual((done["status"], done["words"], done["text"], done["skipped"]), ("done", [], "", []))
        self.assertEqual([r for r in self.fake.requests if r[0] == "POST"], [])

    def test_queued_and_running_carry_retry_after_and_a_position(self):
        gateway = self.start("hang", refine_key_jobs=3)
        first, second = self.accepted(), self.accepted()
        _, other = keys.add(gateway.store, "other")
        third = self.accepted(key=other)
        headers, body = self.wait(first, "running")
        self.assertEqual(body, {"status": "running"})
        self.assertGreaterEqual(int(headers["Retry-After"]), 1)
        status, headers, body = self.poll(second)
        self.assertEqual(body, {"status": "queued", "position": 1})
        self.assertGreaterEqual(int(headers["Retry-After"]), 1)
        self.assertEqual(self.poll(third, key=other)[2], {"status": "queued", "position": 2})

    def test_jobs_run_one_at_a_time_in_order(self):
        self.start("hang")
        first, second = self.accepted(), self.accepted()
        self.wait(first, "running")
        time.sleep(0.1)
        self.assertEqual(len([r for r in self.fake.requests if r[0] == "POST"]), 1)
        self.fake.release.set()
        self.wait(first)
        self.wait(second)
        self.assertEqual(len([r for r in self.fake.requests if r[0] == "POST"]), 2)


class RefusalTest(RefineCase):
    def test_keys_are_checked_on_both_routes(self):
        gateway = self.start()
        job = self.accepted()
        _, unknown = keys.new_key()
        for key in (None, "nonsense", unknown):
            self.error(self.submit(key=key), 401, "unauthorized")
            self.error(self.poll(job, key=key), 401, "unauthorized")
        keys.revoke(gateway.store, "tester")
        self.error(self.poll(job), 401, "unauthorized")

    def test_only_the_key_that_made_a_job_can_read_it(self):
        gateway = self.start()
        job = self.accepted()
        _, other = keys.add(gateway.store, "other")
        theirs = self.poll(job, key=other)
        unknown = self.poll("A" * len(job), key=other)
        self.error(theirs, 404, "not_found")
        self.error(unknown, 404, "not_found")
        self.error(self.poll("x"), 404, "not_found")
        self.error(self.poll("../../etc/passwd"), 404, "not_found")
        self.assertEqual(self.wait(job)[1]["status"], "done")  # and the owner still can

    def test_limits_and_format(self):
        self.start(refine_max_audio=2.0, refine_max_body=200000)
        self.error(self.submit(body=make_wav(2.1)), 413, "too_long")
        self.error(self.submit(body=make_wav(7.0)), 413, "too_large")
        self.error(self.submit(body=b"RIFFnope"), 415, "unsupported_audio")
        self.error(self.submit(body=make_wav(1, rate=44100)), 415, "unsupported_audio")
        self.error(self.submit(content_type="audio/mpeg"), 415, "unsupported_audio")
        self.error(self.submit(path=JOBS + "?language=it%0Ax"), 400, "bad_request")
        with socket.create_connection(("127.0.0.1", self.gateway.port), timeout=5) as s:  # chunked
            s.sendall(("POST %s HTTP/1.1\r\nAuthorization: Bearer %s\r\nContent-Type: audio/wav\r\n"
                       "Transfer-Encoding: chunked\r\n\r\n" % (JOBS, self.gateway.key)).encode())
            answer = b""
            while part := s.recv(4096):
                answer += part
            self.assertTrue(answer.startswith(b"HTTP/1.1 411 "), answer)
            self.assertIn(b"length_required", answer)
        self.assertEqual(self.fake.requests, [])

    def test_the_refine_window_may_be_longer_than_a_live_chunk(self):
        self.start(max_audio=1.0, max_body=40000)
        self.assertEqual(self.submit(body=make_wav(3.0))[0], 202)

    def test_wrong_methods(self):
        self.start()
        self.error(self.gateway.request("GET", JOBS), 405, "method_not_allowed")
        result = self.gateway.request("POST", JOBS + "/abcdefghijklmnop", body=b"")
        self.error(result, 405, "method_not_allowed")
        self.assertEqual(result[1]["Allow"], "GET, DELETE")
        self.error(self.gateway.request("GET", JOBS + "/a/b"), 404, "not_found")

    def test_at_most_two_jobs_not_yet_fetched_per_key(self):
        gateway = self.start("hang")
        first, second = self.accepted(), self.accepted()
        result = self.submit()
        self.error(result, 429, "rate_limited")
        self.assertGreaterEqual(int(result[1]["Retry-After"]), 1)
        _, other = keys.add(gateway.store, "other")
        self.accepted(key=other)  # the cap is per key
        self.fake.release.set()
        self.settled(first)
        self.error(self.submit(), 429, "rate_limited")  # done but not fetched still counts
        self.wait(first)
        self.accepted()  # fetched: its place is free

    def test_rate_limit_applies(self):
        self.start(rate_burst=1, rate_per_minute=1)
        self.accepted()
        result = self.submit()
        self.error(result, 429, "rate_limited")
        self.assertIn("Retry-After", result[1])

    def test_refine_audio_counts_toward_the_daily_cap(self):
        self.start(daily_audio=2.0)
        self.wait(self.accepted(body=make_wav(1.5)))
        self.wait(self.accepted(body=make_wav(1.5)))
        self.error(self.submit(), 429, "rate_limited")
        self.error(self.gateway.transcribe(make_wav(0.5)), 429, "rate_limited")


class FailureTest(RefineCase):
    def test_upstream_down_refuses_the_job_with_503(self):
        self.start(refine_url="http://127.0.0.1:1")
        result = self.submit()
        self.error(result, 503, "upstream_unavailable")
        self.assertIn("Retry-After", result[1])

    def test_model_missing_refuses_the_job_with_503(self):
        self.start("missing")
        self.error(self.submit(), 503, "upstream_unavailable")

    def test_a_model_error_fails_the_job(self):
        self.start("http500")
        self.assertEqual(self.wait(self.accepted())[1], {"status": "failed", "error": "model_error"})

    def test_an_unreadable_answer_fails_the_job(self):
        for mode in ("garbage", "bad_words"):
            self.start(mode)
            self.assertEqual(self.wait(self.accepted())[1], {"status": "failed", "error": "model_error"})

    def test_upstream_going_away_under_a_job_fails_it_as_unavailable(self):
        self.start("drop")
        self.assertEqual(self.wait(self.accepted())[1],
                         {"status": "failed", "error": "upstream_unavailable"})

    def test_no_answer_in_time_fails_the_job_as_timeout(self):
        self.start("hang", refine_timeout=0.3)
        self.assertEqual(self.wait(self.accepted())[1], {"status": "failed", "error": "timeout"})

    def test_a_busy_service_is_waited_for(self):
        self.start("busy_once", refine_busy_wait=0.05)
        self.assertEqual(self.wait(self.accepted())[1]["status"], "done")

    def test_a_failed_job_does_not_count_toward_the_daily_cap(self):
        self.start("http500", daily_audio=1.0)
        self.wait(self.accepted(body=make_wav(1.5)))
        self.assertEqual(self.submit()[0], 202)


class CancelTest(RefineCase):
    """v1.1 amendments: DELETE /v1/refine/jobs/{id}."""

    def cancel(self, job, **kwargs):
        return self.gateway.request("DELETE", "%s/%s" % (JOBS, job), **kwargs)

    def posts(self):
        return len([r for r in self.fake.requests if r[0] == "POST"])

    def test_a_queued_job_is_cancelled_and_never_reaches_upstream(self):
        self.start("hang")
        first, second = self.accepted(), self.accepted()
        self.wait(first, "running")
        status, headers, body = self.cancel(second)
        self.assertEqual((status, body), (204, b""))
        self.error(self.poll(second), 404, "not_found")
        third = self.accepted()  # the place is free at once
        self.assertEqual(self.poll(third)[2], {"status": "queued", "position": 1})
        self.fake.release.set()
        self.wait(first)
        self.wait(third)
        self.assertEqual(self.posts(), 2)

    def test_a_running_job_is_abandoned_and_its_result_discarded(self):
        gateway = self.start("hang", daily_audio=1.0)
        first, second = self.accepted(body=make_wav(1.5)), self.accepted()
        self.wait(first, "running")
        self.assertEqual(self.cancel(first)[0], 204)
        self.error(self.poll(first), 404, "not_found")
        self.accepted()  # its place is free while the transcription server still works on it
        self.fake.release.set()
        self.wait(second)
        self.error(self.poll(first), 404, "not_found")
        self.assertIsNone(gateway.httpd.gateway.jobs.peek(first))
        # the abandoned 1.5 s did not count toward the 1 s daily cap; the finished second does
        results = [line["result"] for line in gateway.logs if line.get("event") == "refine_job"]
        self.assertEqual(results[0], "cancelled")

    def test_a_finished_job_can_be_deleted(self):
        self.start()
        first, second = self.accepted(), self.accepted()
        self.settled(first)
        self.settled(second)
        self.assertEqual(self.cancel(first)[0], 204)
        self.error(self.poll(first), 404, "not_found")
        self.accepted()

    def test_only_the_owner_can_cancel(self):
        gateway = self.start("hang")
        job = self.accepted()
        _, other = keys.add(gateway.store, "other")
        self.error(self.cancel(job, key=other), 404, "not_found")
        self.error(self.cancel("A" * len(job)), 404, "not_found")
        self.error(self.cancel(job, key=None), 401, "unauthorized")
        self.assertEqual(self.poll(job)[0], 200)
        self.assertEqual(self.cancel(job)[0], 204)
        self.error(self.cancel(job), 404, "not_found")  # gone: a second cancel is a 404


class SlowUploadTest(RefineCase):
    def test_a_window_may_take_fifteen_minutes_to_arrive(self):
        from muesli_gateway import server
        self.assertGreaterEqual(server.Config.defaults["refine_body_timeout"], 900)
        self.assertEqual(server.Config.defaults["socket_timeout"], 20.0)

    def test_a_slow_upload_outlives_the_live_chunk_limit_but_not_a_stall(self):
        gateway = self.start(body_timeout=0.2, refine_body_timeout=5.0, socket_timeout=0.6)
        body = make_wav(0.5)
        with socket.create_connection(("127.0.0.1", gateway.port), timeout=5) as s:
            s.sendall(("POST %s HTTP/1.1\r\nAuthorization: Bearer %s\r\nContent-Type: audio/wav\r\n"
                       "Content-Length: %d\r\n\r\n" % (JOBS, gateway.key, len(body))).encode())
            for start in range(0, len(body), 4000):  # 5 pieces, 0.2 s apart: 1 s in total
                s.sendall(body[start:start + 4000])
                time.sleep(0.2)
            self.assertTrue(s.recv(4096).startswith(b"HTTP/1.1 202 "))
        with socket.create_connection(("127.0.0.1", gateway.port), timeout=5) as s:
            s.sendall(("POST %s HTTP/1.1\r\nAuthorization: Bearer %s\r\nContent-Type: audio/wav\r\n"
                       "Content-Length: %d\r\n\r\nRIFF" % (JOBS, gateway.key, len(body))).encode())
            self.assertTrue(s.recv(4096).startswith(b"HTTP/1.1 408 "))  # nothing for 0.6 s


class LifetimeTest(RefineCase):
    def test_a_fetched_result_lives_ten_more_minutes(self):
        gateway = self.start()
        job = self.accepted()
        self.wait(job)
        gateway.clock.now += 599
        self.assertEqual(self.poll(job)[2]["status"], "done")
        gateway.clock.now += 2
        self.error(self.poll(job), 404, "not_found")

    def test_an_unfetched_result_lives_one_hour(self):
        gateway = self.start()
        job = self.accepted()
        self.settled(job)
        gateway.clock.now += 3599
        self.accepted()  # any request sweeps; nothing is gone yet
        gateway.clock.now += 2
        self.error(self.poll(job), 404, "not_found")

    def test_the_hour_wins_over_the_ten_minutes(self):
        gateway = self.start()
        job = self.accepted()
        self.settled(job)
        gateway.clock.now += 3500
        self.assertEqual(self.poll(job)[2]["status"], "done")
        gateway.clock.now += 101
        self.error(self.poll(job), 404, "not_found")

    def test_failed_results_expire_the_same_way(self):
        gateway = self.start("http500")
        job = self.accepted()
        self.wait(job)
        gateway.clock.now += 601
        self.error(self.poll(job), 404, "not_found")

    def test_an_expired_job_frees_its_place(self):
        gateway = self.start()
        first, second = self.accepted(), self.accepted()
        self.settled(first)
        self.settled(second)
        self.error(self.submit(), 429, "rate_limited")
        gateway.clock.now += 3601
        self.accepted()

    def test_the_audio_is_dropped_once_upstream_has_it(self):
        gateway = self.start()
        job = self.accepted()
        self.settled(job)
        self.assertIsNone(gateway.httpd.gateway.jobs.peek(job).samples)


class ParseTest(unittest.TestCase):
    """Review S2: null and odd fields in the transcription server's answer are an upstream error."""

    def test_odd_answers_are_upstream_errors(self):
        from muesli_gateway import refine, upstream
        good = {"model": "m", "text": "t", "skipped": [],
                "words": [{"start": 0, "end": 1, "text": "a", "speaker": "0"}]}
        self.assertEqual(refine.parse(json.dumps(good).encode())["words"][0]["end"], 1.0)
        word = good["words"][0]
        for change in ({"text": None}, {"model": None}, {"words": None}, {"words": "abc"},
                       {"words": [None]}, {"skipped": None}, {"skipped": [{"start": 0}]},
                       {"words": [dict(word, text=None)]}, {"words": [dict(word, speaker=0)]},
                       {"words": [dict(word, start=None)]}, {"words": [dict(word, start=True)]},
                       {"words": [dict(word, end=float("nan"))]}, {"words": [dict(word, end="1")]}):
            with self.assertRaises(upstream.UpstreamError, msg=change):
                refine.parse(json.dumps(dict(good, **change)).encode())
        for raw in (b"null", b"5", b"[]", b"\xff"):
            with self.assertRaises(upstream.UpstreamError, msg=raw):
                refine.parse(raw)


class MemoryTest(RefineCase):
    """Review B2: what is deleted must also be gone from the worker's hands."""

    def test_an_expired_result_is_not_kept_alive_by_the_idle_worker(self):
        gateway = self.start()
        jobs = gateway.httpd.gateway.jobs
        job = self.accepted()
        self.settled(job)
        held = weakref.ref(jobs.peek(job))
        jobs.peek(job).answer = AnswerDict(jobs.peek(job).answer)
        answer = weakref.ref(jobs.peek(job).answer)
        time.sleep(0.1)  # the worker is back to waiting
        gateway.clock.now += 3601
        self.error(self.poll(job), 404, "not_found")  # sweeps
        gc.collect()
        self.assertIsNone(held())
        self.assertIsNone(answer())

    def test_a_cancelled_running_job_is_not_kept_alive(self):
        gateway = self.start("hang")
        jobs = gateway.httpd.gateway.jobs
        job = self.accepted()
        self.wait(job, "running")
        held = weakref.ref(jobs.peek(job))
        gateway.request("DELETE", "%s/%s" % (JOBS, job))
        self.fake.release.set()
        deadline = time.monotonic() + 5
        while held() is not None and time.monotonic() < deadline:
            time.sleep(0.05)
            gc.collect()
        self.assertIsNone(held())


class SweepTest(RefineCase):
    """Re-review blocker 1: results expire on time even while the worker is busy."""

    def test_an_expired_result_is_released_while_the_worker_runs_another_job(self):
        gateway = self.start("ok", refine_sweep_every=0.02)
        jobs = gateway.httpd.gateway.jobs
        first = self.accepted()
        self.wait(first)  # fetched: it now lives ten more minutes
        held = weakref.ref(jobs.peek(first))
        self.fake.mode = "hang"
        second = self.accepted()
        self.wait(second, "running")
        while len(self.fake.requests) < 2:  # the transcription server has the second window
            time.sleep(0.01)
        posts = len(self.fake.requests)
        gateway.clock.now += 601
        deadline = time.monotonic() + 5
        while held() is not None and time.monotonic() < deadline:
            time.sleep(0.05)
            gc.collect()
        self.assertIsNone(held())  # no request touched the registry meanwhile
        self.assertEqual(len(self.fake.requests), posts)
        self.fake.release.set()


class DispatchTest(RefineCase):
    """Re-review blocker 2: a job is queued until the transcription server gets it; a cancel before that wins."""

    def test_a_job_cancelled_while_upstream_is_busy_is_never_sent(self):
        self.start("busy_until_release", refine_busy_wait=0.05)
        job = self.accepted()
        time.sleep(0.4)  # the worker is waiting for the service
        self.assertEqual(self.poll(job)[2], {"status": "queued", "position": 1})
        self.assertEqual(self.gateway.request("DELETE", "%s/%s" % (JOBS, job))[0], 204)
        self.fake.release.set()
        time.sleep(0.4)
        self.assertEqual([r for r in self.fake.requests if r[0] == "POST"], [])
        self.error(self.poll(job), 404, "not_found")

    def test_a_job_waiting_for_a_busy_service_still_runs_when_it_frees(self):
        self.start("busy_until_release", refine_busy_wait=0.05)
        job = self.accepted()
        time.sleep(0.2)
        self.assertEqual(self.poll(job)[2]["status"], "queued")
        self.fake.release.set()
        self.assertEqual(self.wait(job)[1]["status"], "done")


class AnswerDict(dict):
    """A dict a weak reference can point at."""


class PrivacyTest(RefineCase):
    def test_log_lines_have_only_the_documented_fields(self):
        gateway = self.start("http500")
        self.wait(self.accepted())
        self.poll("x" * 32)
        gateway.request("DELETE", JOBS + "/" + "x" * 32)
        gateway.request("GET", "/v1/health")
        request = {"ts", "status", "ms", "key", "route", "bytes", "audio_s", "why"}
        job = {"ts", "event", "key", "result", "error", "why", "audio_s", "ms"}
        for line in gateway.logs:
            allowed = job if line.get("event") == "refine_job" else request
            self.assertLessEqual(set(line), allowed, line)
        self.assertEqual({line.get("event") for line in gateway.logs}, {None, "refine_job"})

    def test_the_log_holds_no_text_no_job_id_and_no_key(self):
        gateway = self.start()
        job = self.accepted(path=JOBS + "?language=it")
        self.wait(job)
        logged = json.dumps(gateway.logs)
        self.assertNotIn("Hello", logged)
        self.assertNotIn(job, logged)
        self.assertNotIn(gateway.key, logged)
        self.assertNotIn("language", logged)
        routes = [line.get("route") for line in gateway.logs]
        self.assertIn("refine_submit", routes)
        self.assertIn("refine_get", routes)
        finished = [line for line in gateway.logs if line.get("event") == "refine_job"]
        self.assertEqual((finished[0]["key"], finished[0]["result"], finished[0]["audio_s"]),
                         (gateway.key_id, "done", 1.0))

    def test_answers_are_not_cacheable(self):
        self.start()
        job = self.accepted()
        headers, _ = self.wait(job)
        self.assertEqual(headers["Cache-Control"], "no-store")


if __name__ == "__main__":
    unittest.main()
