"""Shared by the tests: a fake stt-server, a gateway on a spare port, WAV makers."""

import http.client
import http.server
import io
import json
import os
import socket
import tempfile
import threading
import wave

from muesli_gateway import keys, server

FIXTURE = os.path.join(os.path.dirname(__file__), "fixtures", "parakeet-reply.ndjson")


def make_wav(seconds=1.0, rate=16000, channels=1, width=2):
    out = io.BytesIO()
    with wave.open(out, "wb") as w:
        w.setnchannels(channels)
        w.setsampwidth(width)
        w.setframerate(rate)
        w.writeframes(b"\x00" * int(seconds * rate) * channels * width)
    return out.getvalue()


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class FakeUpstream:
    """Stands in for the stt-server. `mode`: ok, http500, error_line, garbage, drop, hang."""

    def __init__(self, mode="ok"):
        self.mode = mode
        self.requests = []  # (method, path, body)
        self.release = threading.Event()
        with open(FIXTURE, "rb") as f:
            self.reply = f.read()
        fake = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def answer(self):
                length = int(self.headers.get("Content-Length") or 0)
                body = self.rfile.read(length)
                fake.requests.append((self.command, self.path, body))
                if fake.mode == "drop":
                    self.connection.close()
                    return
                if fake.mode == "hang":
                    fake.release.wait(10)
                    return
                status, data = 200, fake.reply
                if self.path == "/v1/models":
                    data = b'{"object":"list","data":[]}'
                elif fake.mode == "http500":
                    status, data = 500, b"Internal Server Error"
                elif fake.mode == "error_line":
                    data = b'{"error": {"message": "boom"}}\n'
                elif fake.mode == "garbage":
                    data = b"<html>not json</html>"
                self.send_response(status)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            do_GET = do_POST = answer

        self.httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.httpd.daemon_threads = True
        self.url = "http://127.0.0.1:%d" % self.httpd.server_address[1]
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()

    def close(self):
        self.release.set()
        self.httpd.shutdown()
        self.httpd.server_close()


class FakeRefine:
    """Stands in for the refine service.
    `mode`: ok, http500, garbage, bad_words, drop, hang, missing, busy_once, busy_until_release."""

    REPLY = {"model": "nemotron-3.5-transcribe-30b-a4b-nvfp4", "text": "Hello, world",
             "words": [{"start": 0.48, "end": 0.71, "text": "Hello,", "speaker": "0", "extra": 1},
                       {"start": 0.8, "end": 1.2, "text": "world", "speaker": "300/1"}],
             "skipped": [{"start": 600.0, "end": 900.0, "reason": "loop"}],
             "duration": 1.0, "debug": "not for the client"}

    def __init__(self, mode="ok"):
        self.mode = mode
        self.requests = []  # (method, path, body) of the jobs; health checks are not listed
        self.health_calls = 0
        self.release = threading.Event()
        fake = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def send(self, status, body):
                data = body if isinstance(body, bytes) else json.dumps(body).encode()
                self.send_response(status)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def do_GET(self):
                fake.health_calls += 1
                state = "idle"
                if fake.mode == "missing":
                    state = "missing"
                elif fake.mode == "busy_once" and fake.health_calls <= 3:
                    state = "busy"
                elif fake.mode == "busy_until_release" and not fake.release.is_set():
                    state = "busy"
                self.send(200, {"ok": True, "model": "x", "state": state})

            def do_POST(self):
                body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
                fake.requests.append((self.command, self.path, body))
                if fake.mode == "drop":
                    self.connection.close()
                elif fake.mode == "hang":
                    fake.release.wait(10)
                    self.send(200, fake.REPLY)
                elif fake.mode == "http500":
                    self.send(500, {"error": "model_error"})
                elif fake.mode == "garbage":
                    self.send(200, b"<html>not json</html>")
                elif fake.mode == "bad_words":
                    self.send(200, dict(fake.REPLY, words=[{"start": "soon", "text": 5}]))
                else:
                    self.send(200, fake.REPLY)

        self.httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.httpd.daemon_threads = True
        self.url = "http://127.0.0.1:%d" % self.httpd.server_address[1]
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()

    def close(self):
        self.release.set()
        self.httpd.shutdown()
        self.httpd.server_close()


class Clock:
    def __init__(self):
        self.now = 1000.0

    def __call__(self):
        return self.now


class RunningGateway:
    """A gateway on a spare loopback port with a temp key store and one key."""

    def __init__(self, upstream_url, **settings):
        self.folder = tempfile.TemporaryDirectory()
        self.store = os.path.join(self.folder.name, "keys.json")
        self.key_id, self.key = keys.add(self.store, "tester")
        self.clock = Clock()
        self.logs = []
        self._log = server.log
        server.log = lambda **fields: self.logs.append(fields)
        config = server.Config(environ={}, port=0, keys_file=self.store,
                               upstream_url=upstream_url, **settings)
        self.httpd = server.make_server(config, clock=self.clock)
        self.port = self.httpd.server_address[1]
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()

    def close(self):
        self.httpd.gateway.jobs.close()
        if self.httpd.gateway.recaps is not None:
            self.httpd.gateway.recaps.close()
        self.httpd.shutdown()
        self.httpd.server_close()
        server.log = self._log
        self.folder.cleanup()

    def request(self, method, path, body=None, key="own", headers=None):
        """Return (status, headers, body bytes)."""
        headers = dict(headers or {})
        if key == "own":
            key = self.key
        if key is not None:
            headers["Authorization"] = "Bearer " + key
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=15)
        try:
            connection.request(method, path, body=body, headers=headers)
            response = connection.getresponse()
            return response.status, response.headers, response.read()
        finally:
            connection.close()

    def transcribe(self, body, path="/v1/transcribe", content_type="audio/wav", **kwargs):
        return self.request("POST", path, body=body,
                            headers={"Content-Type": content_type}, **kwargs)
