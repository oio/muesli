"""Refine jobs (docs/gateway-api.md, v1.1): Nemotron on the transcription server, after the meeting.

A job is one window of audio. The client posts it, gets an id, and polls: one
window takes minutes and Cloudflare cuts a proxied request at about 100 s.
Jobs wait in one queue and go to the refine service one at a time, through
its own ssh tunnel.

Everything is in memory. A job's samples are dropped when the transcription server has read
them; its result is deleted 10 minutes after it was first fetched or 1 hour
after it finished, whichever comes first, or at once when the client cancels
the job (DELETE). A restart forgets every job (the
client then gets 404 and keeps its Parakeet transcript).
"""

import collections
import json
import secrets
import threading
import time
import urllib.parse

from . import upstream, wav

class RefineUpstream(upstream.Upstream):
    """The client of the refine service."""

    def __init__(self, url, timeout):
        super().__init__(url, None, timeout)

    def state(self, fresh=False):
        """'missing', 'idle', 'loaded' or 'busy'; None when nothing answers.
        Reused for a few seconds unless `fresh`."""
        with self._health_lock:
            answer, at = self._health
            if not fresh and at and time.monotonic() - at < upstream.HEALTH_CACHE:
                return answer
            answer = None
            try:
                status, data = self._request("GET", "/v1/health", None, {}, upstream.HEALTH_TIMEOUT)
                if status == 200:
                    state = json.loads(data.decode("utf-8")).get("state")
                    answer = state if state in ("missing", "idle", "loaded", "busy") else None
            except (upstream.Unavailable, upstream.UpstreamError, ValueError, AttributeError):
                answer = None
            self._health = (answer, time.monotonic())
            return answer

    def healthy(self):
        """True when a job could be run: the service answers and has its model."""
        return self.state() in ("idle", "loaded", "busy")

    def refine(self, samples, language=None):
        """Return {"model", "text", "words", "skipped"} for one window of samples."""
        path = "/v1/refine"
        if language:
            path += "?" + urllib.parse.urlencode({"language": language})
        status, data = self._request("POST", path, wav.encode(samples),
                                     {"Content-Type": "audio/wav"}, self.timeout)
        if status == 503:
            raise upstream.Unavailable("HTTP 503")
        if status != 200:
            raise upstream.UpstreamError("HTTP %d" % status)
        if len(data) > upstream.MAX_REPLY:
            raise upstream.UpstreamError("reply too large")
        return parse(data)


def parse(data):
    """Check the service's answer and rebuild it: only the contract's fields go on."""
    text, number = upstream.text_field, upstream.number_field
    try:
        reply = json.loads(data.decode("utf-8"))
        if not isinstance(reply["words"], list) or not isinstance(reply["skipped"], list):
            raise TypeError("not a list")
        words = [{"start": round(number(w["start"]), 3), "end": round(number(w["end"]), 3),
                  "text": text(w["text"]), "speaker": text(w["speaker"])}
                 for w in reply["words"]]
        skipped = [{"start": round(number(s["start"]), 3), "end": round(number(s["end"]), 3),
                    "reason": text(s["reason"])} for s in reply["skipped"]]
        return {"model": text(reply["model"]), "text": text(reply["text"]),
                "words": words, "skipped": skipped}
    except (ValueError, KeyError, TypeError, AttributeError) as e:
        raise upstream.UpstreamError("bad reply: %s" % type(e).__name__)


class Job:
    def __init__(self, job_id, key, samples, language, duration):
        self.id, self.key = job_id, key
        self.samples, self.language, self.duration = samples, language, duration
        self.status = "queued"      # queued, running, done, failed
        self.answer = None          # the body of the final GET
        self.finished_at = None
        self.fetched_at = None


class Jobs:
    """The queue, the one worker and the results."""

    event = "refine_job"    # the name of a finished job's log line
    worker_name = "refine"
    # True: a job cancelled while it runs keeps its key's place until the service has
    # answered. Refine jobs free the place at once (contract v1.1); recap jobs hold it.
    hold_cancelled = False

    def __init__(self, service, model_name, key_jobs=2, result_ttl=3600.0, fetched_ttl=600.0,
                 busy_wait=5.0, sweep_every=5.0, clock=time.monotonic, log=lambda **fields: None,
                 on_done=lambda key, seconds: None):
        self.service, self.model_name = service, model_name
        self.key_jobs, self.result_ttl, self.fetched_ttl = key_jobs, result_ttl, fetched_ttl
        self.busy_wait, self.sweep_every = busy_wait, sweep_every
        self.clock, self.log, self.on_done = clock, log, on_done
        self._lock = threading.Condition()
        self._jobs = {}                      # id -> Job
        self._queue = collections.deque()    # ids waiting, oldest first
        self._held = collections.Counter()   # key -> cancelled jobs that still run
        self._closed = False
        self._worker = threading.Thread(target=self._work, daemon=True, name=self.worker_name)
        self._worker.start()
        # Expiry must not wait for the worker (busy for minutes in a model run) or for a request.
        self._sweeper = threading.Thread(target=self._sweep_loop, daemon=True, name=self.worker_name + "-sweep")
        self._sweeper.start()

    def close(self):
        with self._lock:
            self._closed = True
            self._lock.notify_all()

    # --- called by the request handlers ---

    def room(self, key):
        """True when the key may add a job: fewer than key_jobs not yet fetched."""
        with self._lock:
            self._sweep()
            return self._room(key)

    def _room(self, key):
        return self._held[key] + sum(1 for job in self._jobs.values()
                                     if job.key == key and job.fetched_at is None) < self.key_jobs

    def submit(self, key, samples, language, duration):
        """Return the new job's id, or None when the key has no room."""
        with self._lock:
            self._sweep()
            if not self._room(key):
                return None
            job = Job(secrets.token_urlsafe(24), key, samples, language, duration)
            self._jobs[job.id] = job
            if samples:
                self._queue.append(job.id)
                self._lock.notify_all()
            else:  # nothing to transcribe: done without asking the transcription server
                self._finish(job, "done", {"status": "done", "model": self.model_name,
                                           "text": "", "words": [], "skipped": []})
            return job.id

    def get(self, key, job_id):
        """Return the body for GET, or None when the job is not this key's (or gone)."""
        with self._lock:
            self._sweep()
            job = self._jobs.get(job_id)
            # The id is 192 random bits, found by lookup: it cannot be guessed.
            if job is None or job.key != key:
                return None
            if job.status == "queued":
                return {"status": "queued", "position": list(self._queue).index(job.id) + 1}
            if job.status == "running":
                return {"status": "running"}
            if job.fetched_at is None:
                job.fetched_at = self.clock()
            return job.answer

    def cancel(self, key, job_id):
        """DELETE: forget the job, whatever its state. False when it is not this key's.

        A queued job never reaches the transcription server. A running one is abandoned: the transcription server
        finishes the window (it cannot be interrupted), the worker throws the
        result away, and the next job waits for the service meanwhile. The
        key's place is free at once.
        """
        with self._lock:
            self._sweep()
            job = self._jobs.get(job_id)
            if job is None or job.key != key:
                return False
            del self._jobs[job_id]
            job.samples = None
            if self.hold_cancelled and job.status == "running":
                self._held[key] += 1
            if job_id in self._queue:
                self._queue.remove(job_id)
                self._lock.notify_all()  # a worker waiting for the transcription server on this job lets go
            return True

    def finished(self, job_id):
        with self._lock:
            job = self._jobs.get(job_id)
            return job is not None and job.finished_at is not None

    def peek(self, job_id):
        return self._jobs.get(job_id)

    # --- internals (the lock is held) ---

    def _sweep(self):
        now = self.clock()
        for job in list(self._jobs.values()):
            if job.finished_at is None:
                continue
            if now - job.finished_at >= self.result_ttl or \
                    (job.fetched_at is not None and now - job.fetched_at >= self.fetched_ttl):
                del self._jobs[job.id]

    def _sweep_loop(self):
        with self._lock:
            while not self._closed:
                self._lock.wait(self.sweep_every)
                self._sweep()

    def _finish(self, job, status, answer):
        job.samples = None
        job.status, job.answer, job.finished_at = status, answer, self.clock()

    # --- the worker ---

    def _work(self):
        while self._next():
            pass

    def _next(self):
        """Wait for one job and run it. False when the queue is closed.

        One call per job, so that nothing of a job (its samples, its answer)
        stays referenced by the worker while it waits for the next one: what
        the sweep or a cancel deletes is then really gone.

        The job stays `queued` (and cancellable) until the transcription server is free: the
        worker holds only its id while it waits, and the move to `running`
        happens under the lock, only if the job is still first in the queue.
        """
        with self._lock:
            while not self._queue and not self._closed:
                self._lock.wait(60)
            if self._closed:
                return False
            job_id = self._queue[0]
        if not self._wait_for_service(job_id):
            return True  # cancelled while waiting: nothing is sent
        with self._lock:
            if self._closed:
                return False
            if not self._queue or self._queue[0] != job_id:
                return True  # cancelled in the last moment
            self._queue.popleft()
            job = self._jobs[job_id]
            job.status = "running"
            samples, job.samples = job.samples, None
        started = time.monotonic()
        status, answer, why = self._run(samples, job.language)
        del samples
        with self._lock:
            if job.id in self._jobs:
                self._finish(job, status, answer)
            else:  # cancelled while it ran: the result is discarded
                status, answer = "cancelled", {}
                if self._held[job.key] > 0:
                    self._held[job.key] -= 1
                if not self._held[job.key]:
                    del self._held[job.key]
        if status == "done":
            self.on_done(job.key, job.duration)
        self.log(event=self.event, key=job.key, result=status,
                 error=answer.get("error", ""), why=why, **self._measures(job),
                 ms=round((time.monotonic() - started) * 1000))
        return True

    def _measures(self, job):
        """The sizes that go into the job's log line (numbers only)."""
        return {"audio_s": round(job.duration, 2)}

    def _wait_for_service(self, job_id):
        """The service takes one job at a time. If it is still on a job this gateway
        gave up on, wait for it instead of failing this one (at most the job timeout).
        False when the job was cancelled meanwhile."""
        deadline = time.monotonic() + self.service.timeout
        while True:
            with self._lock:
                if self._closed or job_id not in self._queue:
                    return False
            try:
                busy = self.service.state(fresh=True) == "busy"
            except Exception:
                busy = False  # the run reports what is wrong
            if not busy or time.monotonic() >= deadline:
                return True
            with self._lock:  # a cancel notifies; the wait also bounds the poll rate
                if job_id in self._queue and not self._closed:
                    self._lock.wait(self.busy_wait)

    def _run(self, samples, language):
        """Return (status, answer, why) for one job. Never raises."""
        try:
            result = self.service.refine(samples, language)
            return "done", {"status": "done", "model": result["model"], "text": result["text"],
                            "words": result["words"], "skipped": result["skipped"]}, ""
        except upstream.Unavailable as e:
            error, why = "upstream_unavailable", str(e)
        except upstream.TimedOut as e:
            error, why = "timeout", str(e)
        except upstream.UpstreamError as e:
            error, why = "model_error", str(e)
        except Exception as e:  # a bug here must not stop the queue
            error, why = "model_error", "gateway: %s" % type(e).__name__
        return "failed", {"status": "failed", "error": error}, why
