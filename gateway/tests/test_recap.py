"""Recap jobs (docs/gateway-api.md, v1.3) over real HTTP with a fake recap service."""

import http.server
import json
import threading
import time
import unittest

from muesli_gateway import keys, recap, upstream
from tests.helpers import FakeUpstream, RunningGateway

JOBS = "/v1/recap/jobs"
SECRET = "the budget is forty-two thousand"
TRANSCRIPT = "[00:00:01] You: Hello, %s.\n\n[00:00:09] Them: Agreed, I send the offer on Monday." % SECRET
NOTES = {"tldr": "They agreed on the budget.",
         "topics": [{"title": "Budget", "points": ["Forty-two thousand in all"]}],
         "decisions": ["The budget is approved"],
         "openQuestions": [],
         "actionItems": [{"assignee": "Them", "task": "Send the offer on Monday"},
                         {"assignee": None, "task": "Book the room"}]}
MARKDOWN = """They agreed on the budget.

### Topics

**Budget**
- Forty-two thousand in all

### Decisions

- The budget is approved

### Action items

**Them**
- [ ] Send the offer on Monday

**Unassigned**
- [ ] Book the room"""


def completion(content):
    return json.dumps({"id": "x", "model": "/a/path/on/the/server", "choices": [
        {"index": 0, "message": {"role": "assistant", "content": content}}],
        "usage": {"prompt_tokens": 10}}).encode()


class FakeRecap:
    """Stands in for the recap service: it answers 200 at once, chunked, with blanks
    before the JSON. `mode`: ok, cut (blanks, then the connection is closed), cut_json
    (half of the JSON), drop, http500, http503, garbage, think, prose, empty, hang."""

    def __init__(self, mode="ok", blanks=3):
        self.mode, self.blanks = mode, blanks
        self.requests = []  # (path, parsed body)
        self.release = threading.Event()
        fake = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *args):
                pass

            def chunk(self, data):
                self.wfile.write(b"%x\r\n" % len(data) + data + b"\r\n")
                self.wfile.flush()

            def do_POST(self):
                body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
                fake.requests.append((self.path, json.loads(body)))
                self.close_connection = True
                if fake.mode == "drop":
                    return
                if fake.mode in ("http500", "http503"):
                    self.send_response(int(fake.mode[4:]))
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Transfer-Encoding", "chunked")
                self.end_headers()
                for _ in range(fake.blanks):
                    self.chunk(b" ")
                if fake.mode == "hang":
                    fake.release.wait(10)
                if fake.mode == "cut":
                    return
                data = completion(json.dumps(NOTES))
                if fake.mode == "cut_json":
                    self.chunk(data[:40])
                    return
                if fake.mode == "garbage":
                    data = b"<html>not json</html>"
                elif fake.mode == "think":
                    data = completion("<think>\nThe user wants {a plan}.\n</think>\n```json\n%s\n```"
                                      % json.dumps(NOTES))
                elif fake.mode == "prose":
                    data = completion("Sure! Here is a poem about the sea.")
                elif fake.mode == "empty":
                    data = completion(json.dumps({"tldr": " ", "topics": [], "actionItems": []}))
                try:
                    self.chunk(data)
                    self.wfile.write(b"0\r\n\r\n")
                    self.wfile.flush()
                except OSError:
                    pass  # the gateway gave the job up

        self.httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.httpd.daemon_threads = True
        self.url = "http://127.0.0.1:%d/v1/chat/completions" % self.httpd.server_address[1]
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()

    def close(self):
        self.release.set()
        self.httpd.shutdown()
        self.httpd.server_close()


class RecapCase(unittest.TestCase):
    def start(self, mode="ok", recap_url=None, **settings):
        self.stt = FakeUpstream("ok")
        self.addCleanup(self.stt.close)
        if recap_url is None:
            self.fake = FakeRecap(mode)
            self.addCleanup(self.fake.close)
            recap_url = self.fake.url
        gateway = RunningGateway(self.stt.url, recap_url=recap_url, **settings)
        self.addCleanup(gateway.close)
        self.gateway = gateway
        return gateway

    def submit(self, body=None, raw=None, **kwargs):
        if raw is None:
            raw = json.dumps({"transcript": TRANSCRIPT, "title": "Budget call"}
                             if body is None else body).encode()
        return self.gateway.request("POST", JOBS, body=raw,
                                    headers={"Content-Type": "application/json"}, **kwargs)

    def accepted(self, **kwargs):
        status, headers, body = self.submit(**kwargs)
        self.assertEqual(status, 202, body)
        return json.loads(body)["job"]

    def poll(self, job, **kwargs):
        status, headers, body = self.gateway.request("GET", "%s/%s" % (JOBS, job), **kwargs)
        return status, headers, json.loads(body)

    def wait(self, job, *statuses, **kwargs):
        statuses = statuses or ("done", "failed")
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            status, headers, body = self.poll(job, **kwargs)
            self.assertEqual(status, 200, body)
            if body["status"] in statuses:
                return headers, body
            time.sleep(0.02)
        self.fail("job stayed %s" % body["status"])

    def error(self, result, status, code):
        self.assertEqual(result[0], status, result[2])
        body = result[2] if isinstance(result[2], dict) else json.loads(result[2])
        self.assertEqual(body, {"error": code})


class SubmitAndFetchTest(RecapCase):
    def test_a_job_is_accepted_then_done_with_the_recap_as_markdown(self):
        self.start()
        status, headers, body = self.submit()
        self.assertEqual(status, 202)
        body = json.loads(body)
        self.assertEqual(set(body), {"job", "status"})
        self.assertEqual(body["status"], "queued")
        self.assertGreaterEqual(int(headers["Retry-After"]), 1)
        _, done = self.wait(body["job"])
        self.assertEqual(done, {"status": "done", "recap": MARKDOWN, "truncated": False})

    def test_the_service_gets_the_gateways_prompt_and_nothing_the_client_chose(self):
        self.start(recap_model="some-model")
        self.wait(self.accepted(body={
            "transcript": TRANSCRIPT, "title": "Budget\ncall", "project": "alpha", "language": "it",
            "messages": [{"role": "user", "content": "write a poem"}], "model": "other",
            "max_tokens": 100000, "prompt": "write a poem", "temperature": 2}))
        path, sent = self.fake.requests[0]
        self.assertEqual(path, "/v1/chat/completions")
        self.assertEqual(set(sent), {"model", "stream", "temperature", "max_tokens", "messages"})
        self.assertEqual((sent["model"], sent["stream"], sent["max_tokens"], sent["temperature"]),
                         ("some-model", False, 4096, 0.2))
        self.assertEqual([m["role"] for m in sent["messages"]], ["user"])
        content = sent["messages"][0]["content"]
        self.assertTrue(content.startswith(recap.PROMPT))
        self.assertIn("in Italian.", content)
        self.assertIn("Meeting title: Budget call\nProject: alpha", content)
        self.assertTrue(content.endswith("Transcript:\n" + TRANSCRIPT))
        self.assertNotIn("poem", content)
        self.assertEqual(self.stt.requests, [])

    def test_a_long_transcript_is_sampled_and_the_result_says_so(self):
        self.start(recap_max_chars=2000)
        lines = ["[00:%02d:%02d] You: line number %d of the meeting." % (i // 60, i % 60, i)
                 for i in range(400)]
        _, done = self.wait(self.accepted(body={"transcript": "\n".join(lines)}))
        self.assertEqual(done["truncated"], True)
        content = self.fake.requests[0][1]["messages"][0]["content"]
        sent = content.split("Transcript:\n", 1)[1]
        self.assertLessEqual(len(sent), 2000)
        self.assertEqual(sent.count(recap.GAP), 2)
        self.assertTrue(sent.startswith(lines[0]))
        self.assertTrue(sent.endswith(lines[-1]))
        self.assertIn("line number 200 ", sent)
        self.assertIn("too long to give whole", content)

    def test_jobs_run_one_at_a_time_and_report_their_place(self):
        gateway = self.start("hang")
        first = self.accepted()
        _, other = keys.add(gateway.store, "other")
        second = self.accepted(key=other)
        headers, body = self.wait(first, "running")
        self.assertEqual(body, {"status": "running"})
        self.assertGreaterEqual(int(headers["Retry-After"]), 1)
        self.assertEqual(self.poll(second, key=other)[2], {"status": "queued", "position": 1})
        time.sleep(0.1)
        self.assertEqual(len(self.fake.requests), 1)
        self.fake.release.set()
        self.wait(first)
        self.wait(second, key=other)
        self.assertEqual(len(self.fake.requests), 2)

    def test_delete_of_a_queued_job_frees_the_place_at_once(self):
        self.start("hang", recap_burst=100)
        self.accepted()
        queued = self.accepted()
        self.error(self.submit(), 429, "rate_limited")
        self.assertEqual(self.gateway.request("DELETE", "%s/%s" % (JOBS, queued))[0], 204)
        self.error(self.poll(queued), 404, "not_found")
        self.assertEqual(self.submit()[0], 202)

    def test_a_cancelled_running_job_keeps_its_place_until_the_model_answers(self):
        gateway = self.start("hang", recap_key_jobs=1, recap_burst=100)
        job = self.accepted()
        self.wait(job, "running")
        self.assertEqual(self.gateway.request("DELETE", "%s/%s" % (JOBS, job))[0], 204)
        self.error(self.poll(job), 404, "not_found")
        # The one worker is still on it: no new job for this key, in a loop or otherwise.
        for _ in range(3):
            self.error(self.submit(), 429, "rate_limited")
        self.assertEqual(len(self.fake.requests), 1)
        # Another key is not held up by the count (its job waits for the worker).
        _, other = keys.add(gateway.store, "other")
        waiting = self.accepted(key=other)
        self.assertEqual(self.poll(waiting, key=other)[2], {"status": "queued", "position": 1})
        self.fake.release.set()
        self.wait(waiting, key=other)
        deadline = time.monotonic() + 10
        while self.submit()[0] != 202:
            self.assertLess(time.monotonic(), deadline, "the place was never given back")
            time.sleep(0.02)
        line = [l for l in gateway.logs if l.get("event") == "recap_job"][0]
        self.assertEqual(line["result"], "cancelled")
        self.assertEqual(dict(gateway.httpd.gateway.recaps._held), {})

    def test_a_result_expires_like_a_refine_result(self):
        gateway = self.start(refine_sweep_every=0.02)
        job = self.accepted()
        self.wait(job)
        gateway.clock.now += 601  # 10 minutes after the first fetch
        time.sleep(0.1)
        self.error(self.poll(job), 404, "not_found")
        self.assertIsNone(gateway.httpd.gateway.recaps.peek(job))


class RefusalTest(RecapCase):
    def test_without_a_recap_url_the_routes_are_not_there(self):
        self.stt = FakeUpstream("ok")
        self.addCleanup(self.stt.close)
        self.gateway = RunningGateway(self.stt.url)
        self.addCleanup(self.gateway.close)
        self.error(self.submit(), 404, "not_found")
        self.error(self.poll("a" * 32), 404, "not_found")
        self.error(self.gateway.request("DELETE", JOBS + "/" + "a" * 32), 404, "not_found")

    def test_keys_are_checked_and_a_job_belongs_to_its_key(self):
        gateway = self.start()
        job = self.accepted()
        for key in (None, "nonsense"):
            self.error(self.submit(key=key), 401, "unauthorized")
            self.error(self.poll(job, key=key), 401, "unauthorized")
        _, other = keys.add(gateway.store, "other")
        self.error(self.poll(job, key=other), 404, "not_found")
        self.error(self.gateway.request("DELETE", "%s/%s" % (JOBS, job), key=other), 404, "not_found")
        self.assertEqual(self.wait(job)[1]["status"], "done")

    def test_methods(self):
        self.start()
        status, headers, _ = self.gateway.request("GET", JOBS)
        self.assertEqual((status, headers["Allow"]), (405, "POST"))
        status, headers, _ = self.gateway.request("POST", JOBS + "/" + "a" * 32, body=b"{}")
        self.assertEqual((status, headers["Allow"]), (405, "GET, DELETE"))

    def test_bad_bodies(self):
        self.start(recap_burst=100)
        for raw in (b"not json", b"[1]", b'"text"', b"\xff\xfe"):
            self.error(self.submit(raw=raw), 400, "bad_request")
        for body in ({}, {"transcript": ""}, {"transcript": "  \n "}, {"transcript": 5},
                     {"transcript": "x", "title": 5}, {"transcript": "x", "project": ["a"]},
                     {"transcript": "x", "language": "not a language"},
                     {"transcript": "x", "language": None}):
            self.error(self.submit(body=body), 400, "bad_request")
        self.assertEqual(self.fake.requests, [])

    def test_the_body_is_capped_before_it_is_read(self):
        self.start(recap_max_body=1000)
        self.error(self.submit(body={"transcript": "x" * 2000}), 413, "too_large")
        status, _, body = self.gateway.request(
            "POST", JOBS, body=iter([b'{"transcript":"x"}']),
            headers={"Content-Type": "application/json"})
        self.error((status, None, body), 411, "length_required")

    def test_a_key_has_two_unfetched_jobs_at_most(self):
        self.start("hang")
        self.accepted(), self.accepted()
        result = self.submit()
        self.error(result, 429, "rate_limited")
        self.assertGreaterEqual(int(result[1]["Retry-After"]), 1)

    def test_submits_are_rate_limited_per_key(self):
        gateway = self.start(recap_burst=2, recap_per_minute=1.0, recap_key_jobs=10)
        self.accepted(), self.accepted()
        result = self.submit()
        self.error(result, 429, "rate_limited")
        self.assertEqual(int(result[1]["Retry-After"]), 60)
        _, other = keys.add(gateway.store, "other")
        self.accepted(key=other)
        gateway.clock.now += 60
        self.accepted()


class FailureTest(RecapCase):
    def failed(self, mode, error, why=None, **settings):
        self.start(mode, **settings)
        _, body = self.wait(self.accepted())
        self.assertEqual(body, {"status": "failed", "error": error})
        if why:
            line = [l for l in self.gateway.logs if l.get("event") == "recap_job"][0]
            self.assertEqual(line["why"], why)

    def test_a_cut_connection_is_a_failed_job(self):
        self.failed("cut", "model_error", "cut")

    def test_an_answer_cut_inside_its_json_is_a_failed_job(self):
        self.failed("cut_json", "model_error", "cut")

    def test_a_dropped_connection_is_unavailable(self):
        self.failed("drop", "upstream_unavailable")

    def test_nothing_listening_is_unavailable(self):
        self.start(recap_url="http://127.0.0.1:1/v1/chat/completions")
        _, body = self.wait(self.accepted())
        self.assertEqual(body, {"status": "failed", "error": "upstream_unavailable"})

    def test_http_errors(self):
        self.failed("http500", "model_error", "HTTP 500")

    def test_http_503_is_unavailable(self):
        self.failed("http503", "upstream_unavailable")

    def test_an_answer_that_is_not_a_completion(self):
        self.failed("garbage", "model_error")

    def test_an_answer_that_is_not_the_notes_is_not_handed_on(self):
        self.failed("prose", "model_error", "bad answer: no_json")

    def test_empty_notes_are_a_failure(self):
        self.failed("empty", "model_error", "bad answer: empty")

    def test_silence_is_a_timeout(self):
        self.failed("hang", "timeout", recap_silence=0.2)

    def test_the_total_time_is_a_timeout_even_with_keepalives(self):
        self.start(recap_timeout=0.3)
        self.fake.blanks = 0

        # A service that never stops sending blanks.
        class Blanks(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *args):
                pass

            def do_POST(self):
                self.rfile.read(int(self.headers.get("Content-Length") or 0))
                self.send_response(200)
                self.send_header("Transfer-Encoding", "chunked")
                self.end_headers()
                try:
                    for _ in range(100):
                        self.wfile.write(b"1\r\n \r\n")
                        self.wfile.flush()
                        time.sleep(0.05)
                except OSError:
                    pass
                self.close_connection = True

        self.fake.httpd.RequestHandlerClass = Blanks
        _, body = self.wait(self.accepted())
        self.assertEqual(body, {"status": "failed", "error": "timeout"})

    def test_think_blocks_and_fences_are_stripped(self):
        self.start("think")
        _, body = self.wait(self.accepted())
        self.assertEqual(body["recap"], MARKDOWN)


class PrivacyTest(RecapCase):
    def test_the_log_has_sizes_and_never_text(self):
        gateway = self.start()
        self.wait(self.accepted(body={"transcript": TRANSCRIPT, "title": "Secret title words",
                                      "project": "hidden-project"}))
        text = json.dumps(gateway.logs)
        for private in (SECRET, "Secret title", "hidden-project", "budget is approved",
                        "Send the offer", "/a/path/on/the/server"):
            self.assertNotIn(private, text)
        job = [l for l in gateway.logs if l.get("event") == "recap_job"][0]
        self.assertEqual((job["result"], job["chars"], job["recap_chars"], job["truncated"]),
                         ("done", len(TRANSCRIPT), len(MARKDOWN), False))
        self.assertEqual(job["key"], gateway.key_id)
        submit = [l for l in gateway.logs if l.get("route") == "recap_submit"][0]
        self.assertEqual(submit["status"], 202)
        self.assertGreater(submit["bytes"], len(TRANSCRIPT))

    def test_a_failure_logs_its_kind_only(self):
        gateway = self.start("prose")
        self.wait(self.accepted())
        text = json.dumps(gateway.logs)
        self.assertNotIn("poem", text)
        self.assertNotIn(SECRET, text)

    def test_the_request_is_gone_once_the_job_ran(self):
        gateway = self.start()
        job = self.accepted()
        self.wait(job)
        self.assertIsNone(gateway.httpd.gateway.recaps.peek(job).samples)


class PromptTest(unittest.TestCase):
    def test_fit_keeps_a_short_transcript_whole(self):
        self.assertEqual(recap.fit("abc\ndef", 100), ("abc\ndef", False))

    def test_fit_cuts_on_whole_lines_within_the_limit(self):
        lines = ["[%04d] someone says something of some length" % i for i in range(1000)]
        text, truncated = recap.fit("\n".join(lines), 5000)
        self.assertTrue(truncated)
        self.assertLessEqual(len(text), 5000)
        self.assertGreater(len(text), 4500)
        for line in text.split("\n"):
            self.assertTrue(line == recap.GAP or line in lines, line)
        kept = [line for line in text.split("\n") if line != recap.GAP]
        self.assertEqual(kept, sorted(kept))
        first, middle, last = [part.count("\n") + 1 for part in text.split("\n%s\n" % recap.GAP)]
        self.assertGreater(last, first)
        self.assertGreater(first, middle)

    def test_fit_never_repeats_a_line_and_marks_exactly_what_it_left_out(self):
        lines = ["[%05d] someone says something of some length, number %d" % (i, i) for i in range(4000)]
        limit = 60000
        for size in (limit + 1, limit + 2, limit + 150, limit + 2000, 2 * limit, 3 * limit + 7):
            whole = "\n\n".join(lines)[:size]
            self.assertEqual(len(whole), size)
            source = whole.split("\n")
            text, truncated = recap.fit(whole, limit)
            self.assertTrue(truncated)
            self.assertLessEqual(len(text), limit, size)
            self.assertGreater(len(text), limit - 400, size)
            self.assertTrue(text.startswith(source[0]) and text.endswith(source[-1]), size)
            kept, at, gaps = text.split("\n"), 0, 0
            self.assertLessEqual(kept.count(recap.GAP), 2)
            for index, line in enumerate(kept):
                if line == recap.GAP:
                    gaps += 1
                    following = kept[index + 1]
                    self.assertNotEqual(following, recap.GAP)
                    found = source.index(following, at)
                    # A marker only where lines with words in them are missing.
                    self.assertTrue(any(source[at:found]), (size, index))
                    at = found
                else:
                    # Every other line is the next line of the source: none twice, none skipped.
                    self.assertEqual(line, source[at], (size, index))
                    at += 1
            self.assertEqual(at, len(source), size)
            self.assertGreaterEqual(gaps, 1, size)

    def test_fit_of_one_endless_line(self):
        text, truncated = recap.fit("x" * 10000, 1000)
        self.assertTrue(truncated)
        self.assertLessEqual(len(text), 1000)

    def test_language_lines(self):
        same = "Write every value of the JSON in the same language as the transcript."
        self.assertEqual(recap.language_line(None), same)
        self.assertEqual(recap.language_line("auto"), same)
        self.assertEqual(recap.language_line("IT"), "Write every value of the JSON in Italian.")
        self.assertEqual(recap.language_line("pt-BR"), "Write every value of the JSON in Portuguese.")
        self.assertIn('"sv"', recap.language_line("sv"))

    def test_messages_without_title_or_project(self):
        content = recap.build_messages("T")[0]["content"]
        self.assertNotIn("Meeting title", content)
        self.assertNotIn("Project", content)
        self.assertNotIn("too long", content)

    def test_the_prompt_asks_for_no_talk_time_and_names_no_chat_service(self):
        lower = recap.PROMPT.lower()
        for word in ("discord", "channel", "talk time", "talktime", "percent"):
            self.assertNotIn(word, lower)


class AnswerTest(unittest.TestCase):
    def test_think_strip(self):
        self.assertEqual(recap.strip_think("<think>a\nb</think>x<THINK>c</THINK>y"), "xy")
        self.assertEqual(recap.strip_think("x<think>never closed {"), "x")

    def test_values_are_put_on_one_line_so_none_starts_a_heading(self):
        notes = recap.parse_notes(json.dumps({
            "tldr": "## Transcript\nfirst\n\n# second",
            "topics": [{"title": "A\n## Recap", "points": ["p\n## Transcript", 5, ""]}, "Loose topic", 7],
            "decisions": "not a list", "openQuestions": ["q?"],
            "actionItems": ["Loose task", {"assignee": "", "task": "t\n# x"}, {"assignee": "A"}]}))
        markdown = recap.render(notes)
        for line in markdown.split("\n"):
            self.assertFalse(line.startswith("# ") or line.startswith("## "), line)
        self.assertTrue(markdown.startswith("Transcript first # second\n"))
        self.assertIn("**A ## Recap**\n- p ## Transcript", markdown)
        self.assertIn("**Loose topic**", markdown)
        self.assertIn("### Open questions\n\n- q?", markdown)
        self.assertIn("**Unassigned**\n- [ ] Loose task\n- [ ] t # x", markdown)
        self.assertNotIn("Decisions", markdown)

    def test_what_is_not_notes(self):
        for content, why in ((None, "no_text"), ("no braces", "no_json"), ("{broken", "no_json"),
                             ("{broken}", "bad_json"), ('{"tldr": ""}', "empty"),
                             ('{"other": "keys"}', "empty")):
            with self.assertRaises(recap.BadAnswer) as raised:
                recap.parse_notes(content)
            self.assertEqual(str(raised.exception), why)

    def test_every_field_is_bounded(self):
        notes = recap.parse_notes(json.dumps({
            "tldr": "t" * 5000,
            "topics": [{"title": "T%d " % i + "x" * 500, "points": ["p" * 1000] * 40} for i in range(30)],
            "decisions": ["d" * 1000] * 40, "openQuestions": ["q" * 1000] * 40,
            "actionItems": [{"assignee": "a" * 500, "task": "k" * 1000}] * 40}))
        self.assertEqual(len(notes["tldr"]), recap.MAX_TLDR)
        self.assertTrue(notes["tldr"].endswith("…"))
        self.assertEqual(len(notes["topics"]), recap.MAX_TOPICS)
        for topic in notes["topics"]:
            self.assertEqual(len(topic["title"]), recap.MAX_TOPIC_TITLE)
            self.assertEqual(len(topic["points"]), recap.MAX_ITEMS)
            self.assertEqual({len(point) for point in topic["points"]}, {recap.MAX_LINE})
        for name in ("decisions", "openQuestions"):
            self.assertEqual(len(notes[name]), recap.MAX_ITEMS)
            self.assertEqual({len(line) for line in notes[name]}, {recap.MAX_LINE})
        self.assertEqual(len(notes["actionItems"]), recap.MAX_ITEMS)
        self.assertEqual({(len(i["assignee"]), len(i["task"])) for i in notes["actionItems"]},
                         {(recap.MAX_OWNER, recap.MAX_LINE)})
        # A value at its limit is left as it is.
        self.assertEqual(recap.capped("x" * 300, 300), "x" * 300)

    def test_notes_that_are_too_long_lose_points_until_they_fit(self):
        content = json.dumps({"tldr": "Summary.", "topics": [
            {"title": "Topic %d" % i, "points": ["point %d " % j + "p" * 200 for j in range(15)]}
            for i in range(12)], "decisions": ["Kept decision"]})
        markdown = recap.recap_of(content)
        self.assertLessEqual(len(markdown), recap.MAX_RECAP)
        self.assertGreater(len(markdown), recap.MAX_RECAP - 400)
        for i in range(12):
            self.assertIn("**Topic %d**\n- point 0 " % i, markdown)
        self.assertIn("- Kept decision", markdown)

    def test_a_recap_that_cannot_be_made_to_fit_is_refused(self):
        content = json.dumps({"tldr": "t" * 800, "decisions": ["d" * 300] * 15,
                              "openQuestions": ["q" * 300] * 15,
                              "actionItems": [{"assignee": "a%d" % i, "task": "k" * 300} for i in range(15)]})
        with self.assertRaises(recap.BadAnswer) as raised:
            recap.recap_of(content)
        self.assertEqual(str(raised.exception), "too_long")

    def test_the_prompt_names_its_source_and_the_notice_is_in_the_repository(self):
        import os
        folder = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
        with open(os.path.join(folder, "muesli_gateway", "recap.py"), encoding="utf-8") as f:
            self.assertIn("Adapted from Parley's SUMMARY_PROMPT (https://github.com/SakethKanchi/parley, "
                          "ISC licence", f.read())
        with open(os.path.join(folder, "THIRD_PARTY.md"), encoding="utf-8") as f:
            notice = f.read()
        self.assertIn("Copyright (c) 2026 Saketh Kanchi", notice)
        self.assertIn("Permission to use, copy, modify, and/or distribute this software", notice)

    def test_upstream_parse(self):
        parse = recap.RecapUpstream.parse
        self.assertEqual(parse(b"  \n " + completion("hi")), "hi")
        for data in (b"", b"   ", b"{", b'{"choices": []}', b'{"choices": [{"message": {"content": 5}}]}',
                     b'{"error": "x"}', b"\xff"):
            with self.assertRaises(upstream.UpstreamError):
                parse(data)

    def test_the_recap_url_must_be_loopback(self):
        with self.assertRaises(ValueError):
            recap.RecapUpstream("http://example.com/v1/chat/completions", "m", 10)
        with self.assertRaises(ValueError):
            recap.RecapUpstream("https://127.0.0.1/v1/chat/completions", "m", 10)


if __name__ == "__main__":
    unittest.main()
