"""The release files: /appcast.xml, /download/muesli-<version>.dmg, /download/latest."""

import http.client
import json
import os
import socket
import tempfile
import time
import unittest

from tests.helpers import FakeUpstream, RunningGateway, make_wav

APPCAST = b'<?xml version="1.0"?><rss version="2.0"><channel/></rss>\n'
DMG = bytes(range(256)) * 40  # 10,240 bytes
BIG = 64 * 1024 * 1024        # larger than any socket buffer: the server has to wait for the reader


class DownloadCase(unittest.TestCase):
    def start(self, files=None, release_dir=None, **settings):
        self.fake = FakeUpstream()
        self.addCleanup(self.fake.close)
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.outside = os.path.join(folder.name, "secret.txt")
        with open(self.outside, "wb") as f:
            f.write(b"not for anyone")
        self.releases = os.path.join(folder.name, "current")
        os.mkdir(self.releases)
        if files is None:
            files = {"appcast.xml": APPCAST, "muesli-1.0.1.dmg": DMG}
        for name, data in files.items():
            with open(os.path.join(self.releases, name), "wb") as f:
                f.write(data)
        gateway = RunningGateway(self.fake.url,
                                 release_dir=self.releases if release_dir is None else release_dir,
                                 **settings)
        self.addCleanup(gateway.close)
        return gateway

    def big(self, name="muesli-2.0.0.dmg"):
        with open(os.path.join(self.releases, name), "wb") as f:
            f.truncate(BIG)
        return "/download/" + name

    def stalled(self, gateway, path):
        """Ask for a file and read nothing of it."""
        connection = socket.create_connection(("127.0.0.1", gateway.port), timeout=10)
        self.addCleanup(connection.close)
        connection.sendall(("GET %s HTTP/1.1\r\nHost: x\r\n\r\n" % path).encode())
        self.assertTrue(connection.recv(12).startswith(b"HTTP/1.1 200"))
        return connection

    def wait_for_log(self, gateway, **fields):
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            for line in gateway.logs:
                if all(line.get(name) == value for name, value in fields.items()):
                    return line
            time.sleep(0.02)
        self.fail("no log line with %r in %r" % (fields, gateway.logs))

    def not_found(self, result):
        self.assertEqual(result[0], 404, result[2])
        self.assertEqual(json.loads(result[2]), {"error": "not_found"})


class HappyPathTest(DownloadCase):
    def test_the_appcast_needs_no_key(self):
        status, headers, body = self.start().request("GET", "/appcast.xml", key=None)
        self.assertEqual((status, body), (200, APPCAST))
        self.assertEqual(headers["Content-Type"], "application/xml")
        self.assertEqual(headers["Content-Length"], str(len(APPCAST)))
        self.assertEqual(headers["Cache-Control"], "public, max-age=300")

    def test_a_versioned_dmg_needs_no_key(self):
        status, headers, body = self.start().request("GET", "/download/muesli-1.0.1.dmg", key=None)
        self.assertEqual((status, body), (200, DMG))
        self.assertEqual(headers["Content-Type"], "application/x-apple-diskimage")
        self.assertEqual(headers["Content-Length"], str(len(DMG)))
        self.assertEqual(headers["Cache-Control"], "public, max-age=86400, immutable")
        self.assertEqual(headers["Content-Disposition"], 'attachment; filename="muesli-1.0.1.dmg"')
        self.assertEqual(headers["X-Content-Type-Options"], "nosniff")
        self.assertEqual(headers["Accept-Ranges"], "bytes")
        self.assertTrue(headers["ETag"].startswith('"'))

    def test_a_key_changes_nothing_and_the_appcast_may_have_a_query(self):
        gateway = self.start()
        self.assertEqual(gateway.request("GET", "/appcast.xml?x=1")[2], APPCAST)
        self.assertEqual(gateway.request("GET", "/download/muesli-1.0.1.dmg", key="nonsense")[2], DMG)

    def test_head_gives_the_headers_without_the_file(self):
        gateway = self.start()
        for path, data in (("/appcast.xml", APPCAST), ("/download/muesli-1.0.1.dmg", DMG)):
            got = gateway.request("GET", path, key=None)
            status, headers, body = gateway.request("HEAD", path, key=None)
            self.assertEqual((status, body), (200, b""))
            self.assertEqual(headers["Content-Length"], str(len(data)))
            for name in ("Content-Type", "Cache-Control", "ETag", "Last-Modified"):
                self.assertEqual(headers[name], got[1][name])

    def test_latest_redirects_to_the_newest_version(self):
        gateway = self.start({"appcast.xml": APPCAST, "muesli-1.0.9.dmg": b"a", "muesli-1.0.10.dmg": b"b",
                              "muesli-1.0.2.dmg": b"c", "muesli-9.dmg": b"no", "notes.txt": b"no"})
        for method in ("GET", "HEAD"):
            status, headers, body = gateway.request(method, "/download/latest", key=None)
            self.assertEqual((status, body), (302, b""))
            self.assertEqual(headers["Location"], "/download/muesli-1.0.10.dmg")
            self.assertEqual(headers["Cache-Control"], "public, max-age=300")
        self.assertEqual(gateway.request("GET", headers["Location"], key=None)[2], b"b")

    def test_the_cache_times_are_settings(self):
        gateway = self.start(appcast_max_age=60, dmg_max_age=31536000)
        self.assertEqual(gateway.request("GET", "/appcast.xml")[1]["Cache-Control"], "public, max-age=60")
        self.assertEqual(gateway.request("GET", "/download/muesli-1.0.1.dmg")[1]["Cache-Control"],
                         "public, max-age=31536000, immutable")


class CacheBustTest(DownloadCase):
    """Review #12, S1: Cloudflare keeps one copy per query string, so each new query
    would make this Mac send the whole DMG again."""

    def test_a_query_on_a_dmg_is_not_served(self):
        gateway = self.start()
        for path in ("/download/muesli-1.0.1.dmg?r=1", "/download/muesli-1.0.1.dmg?",
                     "/download/muesli-1.0.1.dmg?a=1&b=2", "/download/latest?r=1", "/download/latest?",
                     "/download/muesli-1.0.1.dmg??", "/download/?x"):
            for method in ("GET", "HEAD"):
                status, headers, body = gateway.request(method, path, key=None)
                self.assertEqual(status, 404, path)
                self.assertEqual(headers["Cache-Control"], "no-store", path)
                self.assertNotIn("Location", headers)
            self.not_found(gateway.request("GET", path, key=None))

    def test_a_refused_query_sends_no_file_and_takes_no_place(self):
        gateway = self.start(download_concurrency=1)
        path = self.big()
        held = self.stalled(gateway, path)
        self.assertEqual(gateway.request("GET", "/download/muesli-1.0.1.dmg?x=1", key=None)[0], 404)
        line = self.wait_for_log(gateway, status=404, route="download")
        self.assertEqual(line["sent"], 0)
        held.close()

    def test_an_encoded_question_mark_is_just_a_wrong_name(self):
        self.not_found(self.start().request("GET", "/download/muesli-1.0.1.dmg%3Fx=1", key=None))


class RefusalTest(DownloadCase):
    def test_only_release_files_are_served(self):
        gateway = self.start({"appcast.xml": APPCAST, "muesli-1.0.1.dmg": DMG, "release.json": b"{}",
                              "muesli-1.0.1.dmg.part": b"x", ".muesli-1.0.1.dmg": b"x"})
        os.mkdir(os.path.join(self.releases, "muesli-3.0.0.dmg"))
        for path in ("/download/../secret.txt", "/download/..", "/download/", "/download",
                     "/download/%2e%2e%2fsecret.txt", "/download/..%2fsecret.txt",
                     "/download/muesli-1.0.1.dmg/../../secret.txt", "/download/muesli-1.0.1.dmg/",
                     "/download//muesli-1.0.1.dmg", "/download/./muesli-1.0.1.dmg",
                     "/download/sub/muesli-1.0.1.dmg", "/download/muesli-1.0.1.dmg%00",
                     "/download/muesli-1.0.1.dmg%0a", "/download/release.json", "/download/appcast.xml",
                     "/download/muesli-1.0.1.dmg.part", "/download/.muesli-1.0.1.dmg",
                     "/download/muesli-1.0.1.DMG", "/download/muesli-1.0.2.dmg", "/download/muesli-.dmg",
                     "/download/muesli-1.dmg", "/download/muesli-1.0.1-beta.dmg", "/download/muesli-3.0.0.dmg",
                     "/download/muesli-" + "1." * 300 + "1.dmg", "/appcast.xml/", "/appcast.xml/..",
                     "/APPCAST.XML", "/download/latest/", "/download/Latest"):
            for method in ("GET", "HEAD"):
                status, _, body = gateway.request(method, path, key=None)
                self.assertEqual(status, 404, path)
                self.assertNotIn(b"not for anyone", body)
            self.not_found(gateway.request("GET", path, key=None))

    def test_a_link_out_of_the_folder_is_not_followed(self):
        gateway = self.start()
        os.symlink(self.outside, os.path.join(self.releases, "muesli-9.9.9.dmg"))
        self.not_found(gateway.request("GET", "/download/muesli-9.9.9.dmg", key=None))
        os.remove(os.path.join(self.releases, "appcast.xml"))
        os.symlink(self.outside, os.path.join(self.releases, "appcast.xml"))
        self.not_found(gateway.request("GET", "/appcast.xml", key=None))
        self.assertEqual(gateway.request("GET", "/download/latest", key=None)[1]["Location"],
                         "/download/muesli-1.0.1.dmg")

    def test_the_folder_itself_may_be_a_link(self):
        gateway = self.start()  # the mirror switches releases by replacing a link
        link = self.releases + "-link"
        os.symlink(self.releases, link)
        gateway.httpd.gateway.config.release_dir = link
        self.assertEqual(gateway.request("GET", "/download/muesli-1.0.1.dmg", key=None)[2], DMG)

    def test_nothing_mirrored_yet(self):
        gateway = self.start({})
        for path in ("/appcast.xml", "/download/latest", "/download/muesli-1.0.1.dmg"):
            self.not_found(gateway.request("GET", path, key=None))
        for folder in ("", os.path.join(self.releases, "missing")):
            gateway.httpd.gateway.config.release_dir = folder
            for path in ("/appcast.xml", "/download/latest", "/download/muesli-1.0.1.dmg"):
                self.not_found(gateway.request("GET", path, key=None))

    def test_read_only(self):
        gateway = self.start()
        for method in ("POST", "PUT", "DELETE", "PATCH", "OPTIONS"):
            for path in ("/appcast.xml", "/download/muesli-1.0.1.dmg", "/download/latest", "/download/x"):
                status, headers, body = gateway.request(method, path, body=b"x" if method != "DELETE" else None)
                self.assertEqual((status, json.loads(body)), (405, {"error": "method_not_allowed"}), path)
                self.assertEqual(headers["Allow"], "GET, HEAD")
        with open(os.path.join(self.releases, "muesli-1.0.1.dmg"), "rb") as f:
            self.assertEqual(f.read(), DMG)

    def test_head_on_the_api_is_still_refused_and_has_no_body(self):
        gateway = self.start()
        for path, status in (("/v1/health", 405), ("/v1/transcribe", 405), ("/nothing", 404)):
            got, headers, body = gateway.request("HEAD", path)
            self.assertEqual((got, body), (status, b""))
        connection = socket.create_connection(("127.0.0.1", gateway.port), timeout=10)
        self.addCleanup(connection.close)
        connection.sendall(b"HEAD /nothing HTTP/1.1\r\nHost: x\r\n\r\n")
        answer = b""
        while True:
            part = connection.recv(65536)
            if not part:
                break
            answer += part
        self.assertTrue(answer.endswith(b"\r\n\r\n"), answer)


class RangeTest(DownloadCase):
    def get(self, value, **more):
        if not hasattr(self, "gateway"):
            self.gateway = self.start()
        return self.gateway.request("GET", "/download/muesli-1.0.1.dmg", key=None,
                                    headers={"Range": value, **more})

    def test_a_part_of_the_file(self):
        size = len(DMG)
        for value, first, last in (("bytes=2-5", 2, 5), ("bytes=10000-", 10000, size - 1),
                                   ("bytes=-3", size - 3, size - 1), ("bytes=0-0", 0, 0),
                                   ("bytes=10-99999999", 10, size - 1), ("bytes=-99999999", 0, size - 1)):
            status, headers, body = self.get(value)
            self.assertEqual((status, body), (206, DMG[first:last + 1]), value)
            self.assertEqual(headers["Content-Range"], "bytes %d-%d/%d" % (first, last, size))
            self.assertEqual(headers["Content-Length"], str(last - first + 1))

    def test_a_range_past_the_end(self):
        for value in ("bytes=%d-" % len(DMG), "bytes=99999-100000", "bytes=-0"):
            status, headers, body = self.get(value)
            self.assertEqual((status, json.loads(body)), (416, {"error": "range_not_satisfiable"}), value)
            self.assertEqual(headers["Content-Range"], "bytes */%d" % len(DMG))

    def test_ranges_it_does_not_understand_get_the_whole_file(self):
        for value in ("bytes=0-1,5-6", "bytes=5-2", "items=0-1", "bytes=-", "bytes=a-b", "bytes=1-2 ", ""):
            status, headers, body = self.get(value)
            self.assertEqual((status, body), (200, DMG), value)
            self.assertNotIn("Content-Range", headers)

    def test_if_range_must_name_this_file(self):
        etag = self.get("bytes=0-0")[1]["ETag"]
        self.assertEqual(self.get("bytes=2-5", **{"If-Range": etag})[0], 206)
        self.assertEqual(self.get("bytes=2-5", **{"If-Range": '"other"'})[::2], (200, DMG))

    def test_head_ignores_the_range(self):
        gateway = self.start()
        status, headers, _ = gateway.request("HEAD", "/download/muesli-1.0.1.dmg", headers={"Range": "bytes=2-5"})
        self.assertEqual((status, headers["Content-Length"]), (200, str(len(DMG))))


class BoundsTest(DownloadCase):
    def test_downloads_do_not_count_toward_the_api_limits(self):
        gateway = self.start(rate_burst=1, rate_per_minute=1, health_burst=1, health_per_minute=1,
                             poll_burst=1, poll_per_minute=1)
        for _ in range(12):
            for path, status in (("/appcast.xml", 200), ("/download/muesli-1.0.1.dmg", 200),
                                 ("/download/latest", 302), ("/download/muesli-7.7.7.dmg", 404)):
                self.assertEqual(gateway.request("GET", path)[0], status)
        self.assertEqual(gateway.transcribe(make_wav(0.1))[0], 200)
        self.assertEqual(gateway.request("GET", "/v1/health")[0], 200)
        self.assertEqual(gateway.transcribe(make_wav(0.1))[0], 429)
        self.assertEqual(gateway.request("GET", "/appcast.xml")[0], 200)

    def test_only_so_many_downloads_at_once(self):
        gateway = self.start(download_concurrency=2)
        path = self.big()
        held = [self.stalled(gateway, path) for _ in range(2)]
        status, headers, body = gateway.request("GET", path, key=None)
        self.assertEqual((status, json.loads(body)), (503, {"error": "busy"}))
        self.assertEqual(headers["Retry-After"], "10")
        # The rest still answers: the API, the feed, HEAD, the redirect.
        self.assertEqual(gateway.request("GET", "/v1/health")[0], 200)
        self.assertEqual(gateway.request("GET", "/appcast.xml", key=None)[0], 200)
        self.assertEqual(gateway.request("HEAD", path, key=None)[0], 200)
        self.assertEqual(gateway.request("GET", "/download/latest", key=None)[0], 302)
        held[0].close()
        self.wait_for_log(gateway, route="download", status=499)
        self.assertEqual(gateway.request("GET", "/download/muesli-1.0.1.dmg", key=None)[2], DMG)

    def test_a_refused_request_does_not_take_a_place(self):
        gateway = self.start(download_concurrency=1)
        for _ in range(3):
            self.assertEqual(gateway.request("GET", "/download/muesli-7.7.7.dmg")[0], 404)
            self.assertEqual(gateway.request("GET", "/download/muesli-1.0.1.dmg",
                                             headers={"Range": "bytes=99999-"})[0], 416)
            self.assertEqual(gateway.request("HEAD", "/download/muesli-1.0.1.dmg")[0], 200)
            self.assertEqual(gateway.request("GET", "/download/muesli-1.0.1.dmg")[2], DMG)

    def test_a_reader_that_stalls_is_dropped(self):
        gateway = self.start(download_concurrency=1, socket_timeout=0.5)
        started = time.monotonic()
        self.stalled(gateway, self.big())
        line = self.wait_for_log(gateway, route="download", status=499)
        self.assertLess(time.monotonic() - started, 5)
        self.assertLess(line["sent"], BIG)
        self.assertEqual(gateway.request("GET", "/download/muesli-1.0.1.dmg", key=None)[2], DMG)

    def test_a_download_has_a_total_time(self):
        gateway = self.start(download_concurrency=1, download_timeout=0.4)
        connection = http.client.HTTPConnection("127.0.0.1", gateway.port, timeout=10)
        self.addCleanup(connection.close)
        connection.request("GET", self.big())
        response = connection.getresponse()
        got, started = 0, time.monotonic()
        try:
            while time.monotonic() - started < 8:
                part = response.read(256 * 1024)  # a slow reader, never silent for long
                if not part:
                    break
                got += len(part)
                time.sleep(0.05)
        except (http.client.IncompleteRead, OSError):
            pass
        self.assertLess(got, BIG)
        line = self.wait_for_log(gateway, route="download", why="timeout")
        self.assertEqual(line["status"], 200)
        self.assertEqual(gateway.request("GET", "/download/muesli-1.0.1.dmg", key=None)[2], DMG)


class LogTest(DownloadCase):
    def test_the_log_names_the_route_and_the_bytes_sent_never_the_path(self):
        gateway = self.start()
        gateway.request("GET", "/appcast.xml?who=me", key=None)
        gateway.request("GET", "/download/muesli-1.0.1.dmg", headers={"Range": "bytes=0-99"})
        gateway.request("HEAD", "/download/muesli-1.0.1.dmg", key=None)
        gateway.request("GET", "/download/latest", key=None)
        gateway.request("GET", "/download/../secret.txt", key=None)
        lines = [(line["route"], line["status"], line["sent"], line["key"]) for line in gateway.logs]
        self.assertEqual(lines, [("appcast", 200, len(APPCAST), "-"), ("download", 206, 100, "-"),
                                 ("download", 200, 0, "-"), ("download_latest", 302, 0, "-"),
                                 ("download", 404, 0, "-")])
        fields = {"ts", "status", "ms", "key", "route", "bytes", "audio_s", "why", "sent"}
        for line in gateway.logs:
            self.assertLessEqual(set(line), fields)
        logged = json.dumps(gateway.logs)
        for word in ("secret", "who", "muesli-1.0.1", gateway.key):
            self.assertNotIn(word, logged)

    def test_api_lines_are_as_before(self):
        gateway = self.start()
        gateway.request("GET", "/v1/health")
        self.assertNotIn("sent", gateway.logs[0])


if __name__ == "__main__":
    unittest.main()
