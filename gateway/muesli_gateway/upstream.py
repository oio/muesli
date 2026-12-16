"""The client of the stt-server (mlx-audio), reached through the ssh tunnel.

Two kinds of failure, as the API contract has them:
  Unavailable   nothing answers: the tunnel is down or the server behind it is
                (503 upstream_unavailable)
  UpstreamError it answered wrongly, with an error, or not in time
                (502 upstream_error)
Neither carries the server's words to the caller.
"""

import http.client
import json
import math
import threading
import time
import urllib.parse
import uuid

MAX_REPLY = 16 * 1024 * 1024
CONNECT_TIMEOUT = 5
HEALTH_TIMEOUT = 3
HEALTH_CACHE = 5  # seconds an answer about health is reused


class Unavailable(Exception):
    pass


class UpstreamError(Exception):
    pass


class TimedOut(UpstreamError):
    """It did not answer in time (refine jobs report this one apart)."""


def parse(reply):
    """Return (text, sentences) from the server's reply.

    mlx-audio answers NDJSON with status 200: usually one line with the whole
    result (Parakeet: `sentences`, Whisper: `segments`), or one line per
    streamed piece. A failure during generation is an `error` line.
    """
    texts, sentences = [], []
    try:
        lines = [json.loads(line) for line in reply.split("\n") if line.strip()]
        if not lines:
            raise ValueError("empty")
        for item in lines:
            if "error" in item:
                raise UpstreamError("the server reported an error")
            texts.append(text_field(item["text"]))
            # Absent (or null) is not the same as wrongly typed: `false` is an error.
            found = None
            for name in ("sentences", "segments"):
                value = item.get(name)
                if value is None:
                    continue
                if not isinstance(value, list):
                    raise TypeError("sentences are not a list")
                if value or found is None:
                    found = value
                    if value:
                        break
            if not found and item.get("start") is not None and item.get("end") is not None:
                found = [item]
            for s in found or []:
                text = text_field(s["text"]).strip()
                start, end = number_field(s["start"]), number_field(s["end"])
                if text:
                    sentences.append({"text": text, "start": round(start, 3), "end": round(end, 3)})
        return "".join(texts).strip(), sentences
    except (ValueError, KeyError, TypeError, AttributeError) as e:
        raise UpstreamError("bad reply: %s" % type(e).__name__)


def text_field(value):
    if not isinstance(value, str):
        raise TypeError("not text")
    return value


def number_field(value):
    """A finite number (JSON allows NaN in Python's reader; true is not a time)."""
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value):
        raise TypeError("not a number")
    return float(value)


class Upstream:
    def __init__(self, url, model, timeout):
        parts = urllib.parse.urlsplit(url)
        if parts.scheme != "http" or parts.hostname not in ("127.0.0.1", "localhost", "::1"):
            raise ValueError("the upstream must be http on loopback (the ssh tunnel)")
        self.host, self.port = parts.hostname, parts.port or 80
        self.model = model
        self.timeout = timeout
        self._health_lock = threading.Lock()
        self._health = (None, 0.0)

    def _request(self, method, path, body, headers, timeout):
        # No proxy and no redirects: http.client talks to the tunnel directly.
        connection = http.client.HTTPConnection(self.host, self.port, timeout=CONNECT_TIMEOUT)
        try:
            try:
                connection.connect()
            except OSError as e:
                raise Unavailable("no connection: %s" % type(e).__name__)
            connection.sock.settimeout(timeout)
            try:
                connection.request(method, path, body=body, headers=headers)
                response = connection.getresponse()
                data = response.read(MAX_REPLY + 1)
            except TimeoutError:
                raise TimedOut("timed out")
            except (http.client.RemoteDisconnected, ConnectionError) as e:
                # ssh accepts the connection and drops it when nothing listens
                # on the transcription server: the tunnel is up, the server is not.
                raise Unavailable("dropped: %s" % type(e).__name__)
            except (OSError, http.client.HTTPException) as e:
                raise UpstreamError("failed: %s" % type(e).__name__)
            return response.status, data
        finally:
            connection.close()

    def transcribe(self, wav, language=None):
        """Return (text, sentences) for one WAV."""
        boundary = uuid.uuid4().hex
        fields = {"model": self.model}
        if language:
            fields["language"] = language
        body = b""
        for name, value in fields.items():
            body += ('--%s\r\nContent-Disposition: form-data; name="%s"\r\n\r\n%s\r\n'
                     % (boundary, name, value)).encode()
        body += ('--%s\r\nContent-Disposition: form-data; name="file"; filename="audio.wav"\r\n'
                 "Content-Type: audio/wav\r\n\r\n" % boundary).encode()
        body += wav + ("\r\n--%s--\r\n" % boundary).encode()
        status, data = self._request(
            "POST", "/v1/audio/transcriptions", body,
            {"Content-Type": "multipart/form-data; boundary=" + boundary}, self.timeout)
        if status != 200:
            raise UpstreamError("HTTP %d" % status)
        if len(data) > MAX_REPLY:
            raise UpstreamError("reply too large")
        try:
            return parse(data.decode("utf-8"))
        except UnicodeDecodeError:
            raise UpstreamError("bad reply: not UTF-8")

    def healthy(self):
        """True when the server answers its model list. Cached for a few seconds."""
        with self._health_lock:
            answer, at = self._health
            if answer is not None and time.monotonic() - at < HEALTH_CACHE:
                return answer
            try:
                status, _ = self._request("GET", "/v1/models", None, {}, HEALTH_TIMEOUT)
                answer = status == 200
            except (Unavailable, UpstreamError):
                answer = False
            self._health = (answer, time.monotonic())
            return answer
