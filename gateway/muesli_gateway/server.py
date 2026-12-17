"""The muesli gateway: the HTTP service of docs/gateway-api.md.

It listens on 127.0.0.1 only (there is no setting for the address), checks a
personal API key, applies the limits, sends the audio to the stt-server
through the ssh tunnel and returns the transcript. After a meeting it also
takes refine jobs (v1.1, refine.py): windows of the recording that the
refine service transcribes again with Nemotron, and recap jobs (v1.3,
recap.py): the finished transcript, for notes by a language model. Nothing
of a meeting is written to disk. The one file it writes is the shared project list
(projects.py): names that the app offers when a meeting starts.
It also hands out the app itself, without a key and read-only: the Sparkle
feed and the DMGs that the release mirror (mirror.py) put in one folder.
The log has one JSON line per request: key id, bytes, audio seconds, status,
latency. Never audio, transcript text, a key, a path or a query.
"""

import email.utils
import http.server
import json
import os
import re
import socket
import sys
import threading
import time
import urllib.parse

from . import keys, limits, projects, recap, refine, releases, upstream, wav

MIB = 1024 * 1024
LANGUAGE = re.compile(r"^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})?$")
WAV_TYPES = ("audio/wav", "audio/x-wav", "audio/wave", "audio/vnd.wave")
JOBS_PATH = "/v1/refine/jobs"
RECAP_PATH = "/v1/recap/jobs"
PROJECTS_PATH = "/v1/projects"
JOB_ID = re.compile(r"^[A-Za-z0-9_-]{16,64}$")
APPCAST_PATH = "/appcast.xml"
DOWNLOAD_PATH = "/download/"
RANGE = re.compile(r"bytes=([0-9]{0,18})-([0-9]{0,18})")


class Config:
    """Settings, each from an environment variable MUESLI_<NAME>."""

    defaults = {
        "port": 8495,
        "keys_file": keys.DEFAULT_STORE,
        "upstream_url": "http://127.0.0.1:8496",
        "model": "mlx-community/parakeet-tdt-0.6b-v3",
        "max_body": 25 * MIB,          # contract: 413 too_large above
        "max_audio": 600.0,            # contract: 413 too_long above (seconds)
        "piece_seconds": 300.0,        # longer inputs make Parakeet ask for >100 GB
        "rate_per_minute": 10.0,       # per key, sustained
        "rate_burst": 30,              # per key, at once
        "daily_audio": 12 * 3600.0,    # per key, seconds of audio per 24 h
        "key_concurrency": 2,          # per key, requests in work
        "concurrency": 2,              # all keys, requests at the transcription server at once
        "queue_wait": 20.0,            # seconds a request waits for a free slot
        "upstream_timeout": 120.0,     # seconds per piece
        "body_timeout": 120.0,         # seconds to receive the whole body
        "socket_timeout": 20.0,        # seconds of silence on the connection
        "max_connections": 32,
        "health_per_minute": 30.0,
        "health_burst": 10,
        # Wrong keys, per client address: this many different ones within the window (no
        # key is one) block the address for a while: its refused requests get 429
        # too_many_failures. A right key always passes.
        "failure_limit": 10,             # at most 32
        "failure_window": 600.0,         # seconds
        "failure_block": 900.0,          # seconds
        "failure_tracked": 10000,        # addresses remembered at most
        # Refine jobs (contract v1.1): one window of a finished meeting each.
        "refine_url": "http://127.0.0.1:8497",   # the tunnel to the refine service
        "refine_model": "nemotron-3.5-transcribe-30b-a4b-nvfp4",
        "refine_max_body": 40 * MIB,     # contract: 413 too_large above
        "refine_max_audio": 1230.0,      # contract: 413 too_long above (20 min + slack)
        "refine_key_jobs": 2,            # contract: per key, jobs not yet fetched
        "refine_timeout": 1800.0,        # seconds the transcription server has for one window, then "timeout"
        "refine_busy_wait": 5.0,         # seconds between looks at a busy refine service
        "refine_sweep_every": 5.0,       # seconds between sweeps of expired results (own thread)
        "refine_poll": 10,               # Retry-After of 202, queued and running
        "refine_result_ttl": 3600.0,     # contract: a result lives 1 hour after it finished
        "refine_fetched_ttl": 600.0,     # contract: or 10 minutes after its first fetch
        # Seconds to receive a window: 40 MiB on a slow line. The contract asks for at least
        # 15 minutes; a stall (socket_timeout, 20 s without a byte) still ends it with 408.
        "refine_body_timeout": 1200.0,
        "poll_per_minute": 60.0,         # per key, GETs of job status
        "poll_burst": 60,
        # The release files (the feed and the DMGs): no key, read-only, outside the API limits.
        "release_dir": "",               # the folder the mirror fills; empty: these routes answer 404
        "download_concurrency": 8,       # DMGs being sent at once, of max_connections; then 503 busy
        "download_timeout": 3600.0,      # seconds one download may take in all
        "appcast_max_age": 300,          # Cache-Control of the feed and of /download/latest
        "dmg_max_age": 86400,            # Cache-Control of a versioned DMG
        # The shared project list (contract v1.2): a text file the operator edits by hand.
        "projects_file": "",             # empty: /v1/projects answers 404
        "projects_max": 500,             # names; then 409 too_many_projects
        "projects_max_body": 1024,       # bytes of a POST body; then 413 too_large
        "projects_per_minute": 60.0,     # per key, both methods
        "projects_burst": 30,
        # Recap jobs (contract v1.3): notes on a finished transcript, by a language model.
        "recap_url": "",                 # an OpenAI-style chat completions URL on loopback;
                                         # empty: the recap routes answer 404
        "recap_model": "recap",          # the model name sent to it
        "recap_max_body": 512 * 1024,    # contract: 413 too_large above
        "recap_max_chars": 60000,        # of transcript given to the model; a longer one is sampled
        "recap_max_tokens": 4096,        # the model's answer
        "recap_key_jobs": 2,             # contract: per key, jobs not yet fetched
        "recap_per_minute": 0.2,         # per key, submits: 12 an hour sustained
        "recap_burst": 4,                # per key, at once
        "recap_timeout": 1800.0,         # seconds the recap service has in all, then "timeout"
        "recap_silence": 120.0,          # seconds without a byte from it (it sends keep-alives)
        "recap_body_timeout": 120.0,     # seconds to receive the transcript
        "recap_poll": 10,                # Retry-After of 202, queued and running
    }

    def __init__(self, environ=None, **overrides):
        environ = os.environ if environ is None else environ
        for name, default in self.defaults.items():
            value = overrides.get(name, environ.get("MUESLI_" + name.upper()) or default)
            setattr(self, name, type(default)(value))
        self.keys_file = os.path.expanduser(self.keys_file)
        self.release_dir = os.path.expanduser(self.release_dir)
        self.projects_file = os.path.expanduser(self.projects_file)


def log(**fields):
    fields = {"ts": time.strftime("%Y-%m-%dT%H:%M:%S%z"), **fields}
    sys.stdout.write(json.dumps(fields) + "\n")
    sys.stdout.flush()


class Reply(Exception):
    """An answer that ends the request: status, error code and extra headers."""

    def __init__(self, status, error, **headers):
        self.status, self.error, self.headers = status, error, headers


class File:
    """An answer that is a part of an open file: `length` bytes from where it stands."""

    def __init__(self, file, length, close):
        self.file, self.length, self.close = file, length, close


class Gateway:
    """Everything the requests share."""

    def __init__(self, config, clock=time.monotonic):
        self.config = config
        self.keys = keys.KeyStore(config.keys_file,
                                  on_error=lambda why: log(event="key_store_error", why=why))
        self.upstream = upstream.Upstream(config.upstream_url, config.model,
                                          config.upstream_timeout)
        self.rate = limits.RateLimiter(config.rate_per_minute, config.rate_burst, clock)
        self.health_rate = limits.RateLimiter(config.health_per_minute, config.health_burst, clock)
        self.failures = limits.FailureLimiter(
            config.failure_limit, config.failure_window, config.failure_block,
            config.failure_tracked, clock)
        self.daily = limits.AudioCap(config.daily_audio, clock=clock)
        self.in_flight = limits.InFlight(config.key_concurrency)
        self.slots = threading.BoundedSemaphore(config.concurrency)
        self.model_name = config.model.rsplit("/", 1)[-1]
        self.poll_rate = limits.RateLimiter(config.poll_per_minute, config.poll_burst, clock)
        self.refine = refine.RefineUpstream(config.refine_url, config.refine_timeout)
        self.jobs = refine.Jobs(
            self.refine, config.refine_model, key_jobs=config.refine_key_jobs,
            result_ttl=config.refine_result_ttl, fetched_ttl=config.refine_fetched_ttl,
            busy_wait=config.refine_busy_wait, clock=clock,
            sweep_every=config.refine_sweep_every,
            log=log,
            # Refine audio counts toward the key's daily cap, like live audio: once it is done.
            on_done=self.daily.add)
        # Recap jobs: a queue of their own, results kept as long as refine's.
        self.recap_rate = limits.RateLimiter(config.recap_per_minute, config.recap_burst, clock)
        self.recaps = None
        if config.recap_url:
            self.recap = recap.RecapUpstream(
                config.recap_url, config.recap_model, config.recap_timeout,
                silence=config.recap_silence, max_chars=config.recap_max_chars,
                max_tokens=config.recap_max_tokens)
            self.recaps = recap.Jobs(
                self.recap, config.recap_model, key_jobs=config.recap_key_jobs,
                result_ttl=config.refine_result_ttl, fetched_ttl=config.refine_fetched_ttl,
                clock=clock, sweep_every=config.refine_sweep_every, log=log)
        self.downloads = threading.BoundedSemaphore(config.download_concurrency)
        self.projects = (projects.Projects(config.projects_file, config.projects_max)
                         if config.projects_file else None)
        self.projects_rate = limits.RateLimiter(config.projects_per_minute,
                                                config.projects_burst, clock)


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "muesli-gateway"
    sys_version = ""
    gateway = None  # set by make_server

    def setup(self):
        self.timeout = self.gateway.config.socket_timeout
        super().setup()

    def log_message(self, *args):  # the standard log line holds the path
        pass

    def handle_expect_100(self):
        # "100 Continue" is sent by read_body, once the key and the limits
        # are checked: a refused upload is refused before it is sent.
        self.waiting_for_continue = True
        return True

    def send_error(self, code, message=None, explain=None):
        # The base class's own answers (a malformed request, an unknown method).
        self.close_connection = True
        self.send_json(code, {"error": "bad_request"})

    def send_json(self, status, body, **headers):
        # body None: an answer without content (204, 302)
        data = b"" if body is None else json.dumps(body, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        if body is not None:
            self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Connection", "close")
        for name, value in {"Cache_Control": "no-store", **headers}.items():
            self.send_header(name.replace("_", "-"), str(value))
        self.end_headers()
        if getattr(self, "command", None) != "HEAD":
            self.wfile.write(data)
        self.wfile.flush()

    def send_file(self, status, file, headers):
        """Send the headers and, for GET, the bytes: in pieces, so a reader that stalls
        ends on the socket timeout, and nobody holds a place past download_timeout."""
        self.send_response(status)
        self.send_header("Content-Length", str(file.length))
        self.send_header("Connection", "close")
        for name, value in headers.items():
            self.send_header(name.replace("_", "-"), str(value))
        self.end_headers()
        if self.command == "HEAD":
            return
        deadline = time.monotonic() + self.gateway.config.download_timeout
        left = file.length
        while left:
            if time.monotonic() > deadline:
                self.record["why"] = "timeout"  # the client sees a file cut short
                break
            part = file.file.read(min(left, 64 * 1024))
            if not part:
                break
            self.wfile.write(part)
            left -= len(part)
            self.record["sent"] += len(part)

    def do_GET(self):
        self.dispatch("GET")

    def do_POST(self):
        self.dispatch("POST")

    def do_DELETE(self):
        self.dispatch("DELETE")

    def do_HEAD(self):
        self.dispatch("HEAD")

    do_PUT = do_PATCH = do_OPTIONS = lambda self: self.dispatch("other")

    def dispatch(self, method):
        started = time.monotonic()
        self.close_connection = True
        self.record = {"key": "-", "route": "other", "bytes": 0, "audio_s": 0}
        self.refused_blocked = False
        self.unread = self.declared_length() or 0
        try:
            try:
                status, body, headers = self.route(method)
            except Reply as reply:
                status, body, headers = reply.status, {"error": reply.error}, reply.headers
            if isinstance(body, File):
                try:
                    self.send_file(status, body, headers)
                finally:
                    body.close()
            else:
                self.send_json(status, body, **headers)
            self.drain()
        except OSError:  # the client went away
            status = 499
        log(status=status, ms=round((time.monotonic() - started) * 1000), **self.record)

    def declared_length(self):
        value = self.headers.get("Content-Length", "")
        return int(value) if value.isascii() and value.isdigit() else None

    def route(self, method):
        path = urllib.parse.urlsplit(self.path).path
        if path == APPCAST_PATH or path.startswith(DOWNLOAD_PATH):
            if "?" in self.path and path != APPCAST_PATH:
                # Cloudflare caches each query string as a file of its own, so
                # /download/x.dmg?<anything> would make this Mac send the whole DMG
                # every time (review #12, S1). Nothing that is ours asks that way.
                # A bare "?" counts too.
                self.record.update(route="download", sent=0)
                raise Reply(404, "not_found")
            return self.release_file(method, path)
        client = None
        if path.startswith("/v1/"):
            client = limits.client_address(self.client_address[0],
                                           self.headers.get_all("CF-Connecting-IP", []))
            # Until a right key shows otherwise, a blocked address's body gets the short drain.
            self.refused_blocked = bool(self.gateway.failures.blocked(client))
        routes = {"/v1/transcribe": ("POST", "transcribe", self.transcribe),
                  "/v1/health": ("GET", "health", self.health),
                  JOBS_PATH: ("POST", "refine_submit", self.refine_submit)}
        if path in routes:
            allowed, name, action = routes[path]
        elif path == PROJECTS_PATH and self.gateway.projects is not None:
            if method == "POST":
                allowed, name, action = "POST", "projects_add", self.projects_add
            else:
                allowed, name, action = "GET", "projects_list", self.projects_list
        elif path == RECAP_PATH and self.gateway.recaps is not None:
            allowed, name, action = "POST", "recap_submit", self.recap_submit
        elif path.startswith(JOBS_PATH + "/") or (
                path.startswith(RECAP_PATH + "/") and self.gateway.recaps is not None):
            kind = "refine" if path.startswith(JOBS_PATH + "/") else "recap"
            jobs = self.gateway.jobs if kind == "refine" else self.gateway.recaps
            poll = self.gateway.config.refine_poll if kind == "refine" else self.gateway.config.recap_poll
            job_id = path[len(JOBS_PATH if kind == "refine" else RECAP_PATH) + 1:]
            if "/" in job_id:
                raise Reply(404, "not_found")
            if method == "DELETE":
                allowed, name = "DELETE", kind + "_cancel"
                action = lambda key_id: self.job_cancel(jobs, key_id, job_id)
            else:
                allowed, name = "GET", kind + "_get"
                action = lambda key_id: self.job_get(jobs, poll, key_id, job_id)
        else:
            raise Reply(404, "not_found")
        self.record["route"] = name
        if method != allowed:
            several = {"refine_get": "GET, DELETE", "recap_get": "GET, DELETE",
                       "projects_list": "GET, POST"}
            raise Reply(405, "method_not_allowed", Allow=several.get(name, allowed))
        scheme, _, presented = self.headers.get("Authorization", "").partition(" ")
        presented = presented.strip() if scheme.lower() == "bearer" else ""
        key_id = self.gateway.keys.verify(presented)
        failures = self.gateway.failures
        if not key_id:
            wait = failures.blocked(client)
            if wait:
                raise Reply(429, "too_many_failures", Retry_After=wait)
            if failures.fail(client, presented):
                log(event="blocked", client=failures.tag(client), seconds=round(failures.block))
            raise Reply(401, "unauthorized", WWW_Authenticate="Bearer")
        self.refused_blocked = False
        failures.clear(client)
        self.record["key"] = key_id
        return action(key_id)

    def release_file(self, method, path):
        """GET or HEAD of /appcast.xml, /download/muesli-<version>.dmg, /download/latest.
        No key, and none of the per-key limits: a download has its own bounds
        (download_concurrency, download_timeout, the socket timeout). The path is
        not decoded and must be exactly one of the names in releases.py."""
        gateway, config = self.gateway, self.gateway.config
        feed = path == APPCAST_PATH
        self.record.update(route="appcast" if feed else "download", sent=0)
        if method not in ("GET", "HEAD"):
            raise Reply(405, "method_not_allowed", Allow="GET, HEAD")
        if not config.release_dir:
            raise Reply(404, "not_found")
        if path == DOWNLOAD_PATH + "latest":
            self.record["route"] = "download_latest"
            newest = releases.dmgs(config.release_dir)
            if not newest:
                raise Reply(404, "not_found")
            return 302, None, {"Location": DOWNLOAD_PATH + newest[0],
                               "Cache_Control": "public, max-age=%d" % config.appcast_max_age}
        name = releases.APPCAST if feed else path[len(DOWNLOAD_PATH):]
        if not feed and releases.version(name) is None:
            raise Reply(404, "not_found")
        opened = releases.open_file(config.release_dir, name)
        if opened is None:
            raise Reply(404, "not_found")
        file, info = opened
        close = file.close
        try:
            size = info.st_size
            etag = '"%x-%x"' % (size, info.st_mtime_ns)
            headers = {"Content_Type": "application/xml" if feed else "application/x-apple-diskimage",
                       # A versioned DMG never changes: the mirror refuses a name it has
                       # served before with other bytes.
                       "Cache_Control": ("public, max-age=%d" % config.appcast_max_age if feed
                                         else "public, max-age=%d, immutable" % config.dmg_max_age),
                       "ETag": etag,
                       "Last_Modified": email.utils.formatdate(info.st_mtime, usegmt=True),
                       "Accept_Ranges": "bytes",
                       "X_Content_Type_Options": "nosniff"}
            if not feed:
                headers["Content_Disposition"] = 'attachment; filename="%s"' % name
            status, first, length = 200, 0, size
            if method == "GET" and self.headers.get("If-Range", etag) == etag:
                wanted = self.byte_range(self.headers.get("Range", ""), size)
                if wanted:
                    first, length = wanted
                    status = 206
                    headers["Content_Range"] = "bytes %d-%d/%d" % (first, first + length - 1, size)
                    file.seek(first)
            if method == "GET" and not feed:
                if not gateway.downloads.acquire(blocking=False):
                    raise Reply(503, "busy", Retry_After=10)

                def close():
                    file.close()
                    gateway.downloads.release()
        except BaseException:
            file.close()
            raise
        return status, File(file, length, close), headers

    @staticmethod
    def byte_range(header, size):
        """(first byte, length) of a single `bytes=` range; None for the whole file
        (no range, several, or one this does not understand); 416 past the end."""
        match = RANGE.fullmatch(header)
        if not match or not (match.group(1) or match.group(2)):
            return None
        past = Reply(416, "range_not_satisfiable", Content_Range="bytes */%d" % size)
        if not match.group(1):  # the last n bytes
            count = min(int(match.group(2)), size)
            if count == 0:
                raise past
            return size - count, count
        first = int(match.group(1))
        last = min(int(match.group(2)), size - 1) if match.group(2) else size - 1
        if match.group(2) and int(match.group(2)) < first:
            return None
        if first >= size:
            raise past
        return first, last - first + 1

    def health(self, key_id):
        wait = self.gateway.health_rate.take(key_id)
        if wait:
            raise Reply(429, "rate_limited", Retry_After=wait)
        state = "up" if self.gateway.upstream.healthy() else "down"
        return 200, {"ok": True, "upstream": state}, {}

    def check_upload(self, max_body):
        """The checks made on the headers, before any of the body is read.
        Return (declared length, language or None)."""
        content_type = self.headers.get("Content-Type", "").split(";")[0].strip().lower()
        if content_type not in WAV_TYPES:
            raise Reply(415, "unsupported_audio")
        if self.headers.get("Transfer-Encoding"):
            raise Reply(411, "length_required")
        length = self.declared_length()
        if length is None:
            raise Reply(411, "length_required")
        if length > max_body:
            raise Reply(413, "too_large")
        query = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query)
        language = (query.get("language") or [""])[0]
        if language.lower() in ("", "auto"):
            language = None
        elif not LANGUAGE.match(language):
            raise Reply(400, "bad_request")
        return length, language

    def read_audio(self, length, max_audio, timeout):
        """Read the body. Return (samples, seconds of audio)."""
        body = self.read_body(length, timeout)
        self.record["bytes"] = len(body)
        try:
            samples = wav.read_samples(body)
        except wav.BadAudio:
            raise Reply(415, "unsupported_audio")
        del body
        duration = wav.seconds(samples)
        if duration > max_audio:
            raise Reply(413, "too_long")
        self.record["audio_s"] = round(duration, 2)
        return samples, duration

    def transcribe(self, key_id):
        gateway, config = self.gateway, self.gateway.config
        length, language = self.check_upload(config.max_body)
        wait = gateway.rate.take(key_id) or gateway.daily.check(key_id)
        if wait:
            raise Reply(429, "rate_limited", Retry_After=wait)
        if not gateway.in_flight.enter(key_id):
            raise Reply(429, "rate_limited", Retry_After=2)
        try:
            samples, duration = self.read_audio(length, config.max_audio, config.body_timeout)
            text, sentences = self.ask_upstream(samples, language) if samples else ("", [])
            gateway.daily.add(key_id, duration)
        finally:
            gateway.in_flight.leave(key_id)
        return 200, {"text": text, "sentences": sentences, "duration": round(duration, 2),
                     "model": gateway.model_name}, {}

    def refine_submit(self, key_id):
        """POST /v1/refine/jobs: take one window, answer 202 with a job id."""
        gateway, config = self.gateway, self.gateway.config
        length, language = self.check_upload(config.refine_max_body)
        wait = gateway.rate.take(key_id) or gateway.daily.check(key_id)
        if wait:
            raise Reply(429, "rate_limited", Retry_After=wait)
        full = Reply(429, "rate_limited", Retry_After=3 * config.refine_poll)
        if not gateway.jobs.room(key_id):
            raise full
        if not gateway.refine.healthy():  # the transcription server down, the tunnel broken, the model missing
            raise Reply(503, "upstream_unavailable", Retry_After=60)
        if not gateway.in_flight.enter(key_id):
            raise Reply(429, "rate_limited", Retry_After=2)
        try:
            samples, duration = self.read_audio(length, config.refine_max_audio,
                                                config.refine_body_timeout)
        finally:
            gateway.in_flight.leave(key_id)
        job_id = gateway.jobs.submit(key_id, samples, language, duration)
        if job_id is None:
            raise full
        return 202, {"job": job_id, "status": "queued"}, {"Retry_After": config.refine_poll}

    def recap_submit(self, key_id):
        """POST /v1/recap/jobs: take one transcript, answer 202 with a job id.
        The prompt is the gateway's own (recap.py): nothing in the body is one."""
        gateway, config = self.gateway, self.gateway.config
        if self.headers.get("Transfer-Encoding"):
            raise Reply(411, "length_required")
        length = self.declared_length()
        if length is None:
            raise Reply(411, "length_required")
        if length > config.recap_max_body:
            raise Reply(413, "too_large")
        full = Reply(429, "rate_limited", Retry_After=3 * config.recap_poll)
        if not gateway.recaps.room(key_id):
            raise full
        wait = gateway.recap_rate.take(key_id)
        if wait:
            raise Reply(429, "rate_limited", Retry_After=wait)
        if not gateway.in_flight.enter(key_id):
            raise Reply(429, "rate_limited", Retry_After=2)
        try:
            body = self.read_body(length, config.recap_body_timeout)
        finally:
            gateway.in_flight.leave(key_id)
        self.record["bytes"] = len(body)
        try:
            asked = json.loads(body.decode("utf-8"))
        except ValueError:
            raise Reply(400, "bad_request")
        del body
        if not isinstance(asked, dict):
            raise Reply(400, "bad_request")
        transcript = asked.get("transcript")
        fields = [asked.get(name, "") for name in ("title", "project", "language")]
        if not isinstance(transcript, str) or not transcript.strip() or \
                not all(isinstance(value, str) for value in fields):
            raise Reply(400, "bad_request")
        language = fields[2].strip()
        if language.lower() in ("", "auto"):
            language = None
        elif not LANGUAGE.match(language):
            raise Reply(400, "bad_request")
        job_id = gateway.recaps.submit(key_id, recap.Request(
            transcript.strip(), recap.one_line(fields[0], recap.MAX_TITLE),
            recap.one_line(fields[1], recap.MAX_TITLE), language))
        if job_id is None:
            raise full
        return 202, {"job": job_id, "status": "queued"}, {"Retry_After": config.recap_poll}

    def job_get(self, jobs, poll, key_id, job_id):
        """GET /v1/refine/jobs/{id} or /v1/recap/jobs/{id}: the job's state, or its result."""
        wait = self.gateway.poll_rate.take(key_id)
        if wait:
            raise Reply(429, "rate_limited", Retry_After=wait)
        # Another key's job, an unknown id and an expired one look the same.
        body = jobs.get(key_id, job_id) if JOB_ID.match(job_id) else None
        if body is None:
            raise Reply(404, "not_found")
        if body["status"] in ("queued", "running"):
            return 200, body, {"Retry_After": poll}
        return 200, body, {}

    def job_cancel(self, jobs, key_id, job_id):
        """DELETE of a job: cancel a queued one, abandon a running one, delete a
        finished one. The key's place is free at once."""
        wait = self.gateway.poll_rate.take(key_id)
        if wait:
            raise Reply(429, "rate_limited", Retry_After=wait)
        if not (JOB_ID.match(job_id) and jobs.cancel(key_id, job_id)):
            raise Reply(404, "not_found")
        return 204, None, {}

    def projects_list(self, key_id):
        """GET /v1/projects: the shared list, in the file's order."""
        gateway = self.gateway
        wait = gateway.projects_rate.take(key_id)
        if wait:
            raise Reply(429, "rate_limited", Retry_After=wait)
        try:
            return 200, {"projects": gateway.projects.list()}, {}
        except OSError as e:
            raise self.projects_unavailable(e)

    def projects_add(self, key_id):
        """POST /v1/projects {"name": "..."}: 201 when a line was added, 200 when the
        name was there already; both with the list."""
        gateway, config = self.gateway, self.gateway.config
        if self.headers.get("Transfer-Encoding"):
            raise Reply(411, "length_required")
        length = self.declared_length()
        if length is None:
            raise Reply(411, "length_required")
        if length > config.projects_max_body:
            raise Reply(413, "too_large")
        wait = gateway.projects_rate.take(key_id)
        if wait:
            raise Reply(429, "rate_limited", Retry_After=wait)
        body = self.read_body(length, config.socket_timeout)
        self.record["bytes"] = len(body)
        try:
            asked = json.loads(body.decode("utf-8"))
        except ValueError:
            raise Reply(400, "bad_request")
        if not isinstance(asked, dict):
            raise Reply(400, "bad_request")
        try:
            names, added = gateway.projects.add(asked.get("name"))
        except projects.InvalidName:
            raise Reply(400, "invalid_name")
        except projects.TooMany:
            raise Reply(409, "too_many_projects")
        except OSError as e:
            raise self.projects_unavailable(e)
        return (201 if added else 200), {"projects": names}, {}

    def projects_unavailable(self, error):
        # The kind of failure only: the message of an OSError holds the path.
        self.record["why"] = type(error).__name__
        return Reply(503, "projects_unavailable", Retry_After=30)

    def read_body(self, length, timeout):
        if getattr(self, "waiting_for_continue", False):
            self.wfile.write(b"HTTP/1.1 100 Continue\r\n\r\n")
            self.wfile.flush()
        deadline = time.monotonic() + timeout
        parts, left = [], length
        while left:
            if time.monotonic() > deadline:
                raise Reply(408, "timeout")
            try:
                part = self.rfile.read1(min(left, 256 * 1024))
            except TimeoutError:
                raise Reply(408, "timeout")
            if not part:
                self.unread = 0
                raise Reply(400, "bad_request")
            parts.append(part)
            left -= len(part)
            self.unread = left
        return b"".join(parts)

    def ask_upstream(self, samples, language):
        gateway, config = self.gateway, self.gateway.config
        if not gateway.slots.acquire(timeout=config.queue_wait):
            raise Reply(503, "upstream_unavailable", Retry_After=5)
        try:
            texts, sentences = [], []
            for offset, piece in wav.pieces(samples, config.piece_seconds):
                text, found = gateway.upstream.transcribe(piece, language)
                if text:
                    texts.append(text)
                sentences += [{"text": s["text"], "start": round(s["start"] + offset, 3),
                               "end": round(s["end"] + offset, 3)} for s in found]
            return " ".join(texts), sentences
        except upstream.Unavailable as e:
            self.record["why"] = str(e)
            raise Reply(503, "upstream_unavailable", Retry_After=10)
        except upstream.UpstreamError as e:
            self.record["why"] = str(e)
            raise Reply(502, "upstream_error")
        finally:
            gateway.slots.release()

    def drain(self):
        """After an early answer, take what the client is still sending.

        Closing with unread data makes the kernel reset the connection, and
        the client may then never see the answer. Bounded: a known key may
        finish an upload a little over the limit, anyone else gets 64 KiB,
        and nobody more than 5 seconds (a blocked address: 1 second).
        """
        if getattr(self, "waiting_for_continue", False) and self.unread:
            return  # it was told not to send
        cap = 32 * MIB if self.record["key"] != "-" else 64 * 1024
        left = min(self.unread, cap)
        seconds = 1 if self.refused_blocked else 5
        deadline = time.monotonic() + seconds
        self.connection.settimeout(min(seconds, 2))
        try:
            while left > 0 and time.monotonic() < deadline:
                part = self.rfile.read1(min(left, 256 * 1024))
                if not part:
                    break
                left -= len(part)
        except OSError:
            pass


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 64
    address_family = socket.AF_INET

    def __init__(self, address, handler, max_connections):
        self.connections = threading.BoundedSemaphore(max_connections)
        super().__init__(address, handler)

    def process_request(self, request, client_address):
        if not self.connections.acquire(blocking=False):
            self.shutdown_request(request)  # full: drop it rather than queue threads
            return
        super().process_request(request, client_address)

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self.connections.release()

    def handle_error(self, request, client_address):
        kind = sys.exc_info()[0]
        log(event="handler_error", kind=getattr(kind, "__name__", "?"))


def make_server(config, clock=time.monotonic):
    gateway = Gateway(config, clock)
    handler = type("GatewayHandler", (Handler,), {"gateway": gateway})
    server = Server(("127.0.0.1", config.port), handler, config.max_connections)
    server.gateway = gateway
    return server


def main():
    config = Config()
    server = make_server(config)
    log(event="start", port=server.server_address[1], upstream=config.upstream_url,
        rate_per_minute=config.rate_per_minute, rate_burst=config.rate_burst,
        daily_audio=config.daily_audio, concurrency=config.concurrency,
        refine=config.refine_url, refine_key_jobs=config.refine_key_jobs,
        recap=bool(config.recap_url))
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
