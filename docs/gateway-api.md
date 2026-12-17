# muesli gateway API, v1

The muesli app sends meeting audio chunks to the gateway. The gateway checks a per-person
API key, forwards the audio to a transcription server (an mlx-audio stt-server running Parakeet v3)
that it reaches on a loopback address, and returns the transcript. It stores no audio and no transcript; its log holds metadata only (key id, sizes, durations, status,
latency; the exact event schemas are in `gateway/README.md`).

Base URL: configurable in the app (Settings > Gateway). The default is oio's gateway,
`https://muesli.oio.party`; the service in `gateway/` can be run anywhere (`gateway/README.md`).

## Auth
Every request carries `Authorization: Bearer <key>`. Keys are personal (one per team member) and
revocable. A missing, unknown or revoked key gets `401 {"error":"unauthorized"}`; the response never
says which.

Too many different wrong keys from one client address (by default 10 within 10 minutes; no key counts
as one) block it for a while (by default 15 minutes): a `/v1/` request from it with a wrong or missing
key then gets `429 {"error":"too_many_failures"}` instead of `401`, with a `Retry-After` header in
seconds, the time left of the block. A right key always passes, and the download routes are not
affected. Clients should show `too_many_failures` as a problem with the key, not as a rate limit.

## POST /v1/transcribe
- Body: `Content-Type: audio/wav`, 16 kHz mono 16-bit PCM WAV (what MeetingSession chunks already are).
- Query (optional): `language=<iso code>` hint; omitted = auto.
- Limits: body at most 25 MiB (`413 {"error":"too_large"}`); audio at most 10 minutes
  (`413 {"error":"too_long"}`); not a valid WAV of that format: `415 {"error":"unsupported_audio"}`.
- Missing `Content-Length` (chunked upload): `411 {"error":"length_required"}`; an upload that stalls
  (20 s without data, or 120 s in total): `408 {"error":"timeout"}`.
- Rate limit per key: `429 {"error":"rate_limited"}` with a `Retry-After` header in seconds.
- The transcription server down or unreachable: `503 {"error":"upstream_unavailable"}` with `Retry-After`.
  Upstream error or timeout: `502 {"error":"upstream_error"}`.
- 200 response:
```json
{
  "text": "full transcript of the chunk",
  "sentences": [ { "text": "First sentence.", "start": 0.48, "end": 2.91 } ],
  "duration": 29.7,
  "model": "parakeet-tdt-0.6b-v3"
}
```
`start`/`end` are seconds from the start of the uploaded chunk. `sentences` may be empty for
silence; `text` is then "".

## GET /v1/health
With a valid key: `200 {"ok":true,"upstream":"up"|"down"}`. Used by the app's "Test connection".

## Client rules (app side)
- Retry 429/502/503 with backoff (honour Retry-After); never drop a chunk silently: a chunk that still
  fails is marked in the transcript (`[hh:mm:ss] … transcription failed …`) and retried at finalize
  from the meeting WAV.
- 401 stops sending and tells the user to check the API key in Settings.

---

# v1.1: refine jobs (Nemotron 3.5 Transcribe, after the meeting)

As in ora, Parakeet stays the live engine and, after each meeting, the recording is re-transcribed
with NVIDIA Nemotron 3.5 Transcribe 30B-A4B (NVFP4), on the **transcription server**, not on the
laptop. The reference implementation is ora's `NemotronRefiner.swift` (ora commit 941a6a2), which
runs the model locally.

Split of work: the **server** runs the model on one window of audio, including ora's loop handling
(token limit / `isLooped` / text without word timings → re-run as 5-minute pieces; a piece that still
loops is skipped and reported). The **app** cuts the meeting into windows, sends them one at a time,
and does the labelling (You vs remote by mic/system loudness, Sortformer spans, <3-word smoothing),
exactly as ora's `TranscriptRefinement.label`, since it alone has the two channels and the spans.

Jobs are asynchronous because one window takes minutes and a proxy in front of the gateway (Cloudflare, for oio's) cuts requests at about 100 s.

## POST /v1/refine/jobs
- Body: `Content-Type: audio/wav`, 16 kHz mono 16-bit PCM WAV: the L+R mixdown of one window.
- Limits: audio at most 1,230 s (a 20-minute window plus slack), body at most 40 MiB; otherwise
  `413 too_long` / `413 too_large`. Format errors `415 unsupported_audio`.
- Query (optional): `language=<iso code>`.
- Per key at most 2 jobs not yet fetched (queued, running, or done); beyond that `429 rate_limited`
  with `Retry-After`. The refine audio counts toward the key's daily audio cap.
- `202 {"job":"<opaque id>","status":"queued"}` with `Retry-After` (seconds until a poll makes sense).
- Model unavailable (the server down, out of memory, model missing): `503 {"error":"upstream_unavailable"}`.

## GET /v1/refine/jobs/{id}
Only the key that created the job may read it; any other key, an unknown or an expired id gets
`404 {"error":"not_found"}`.
- `200 {"status":"queued","position":2}` or `{"status":"running"}`, with `Retry-After`.
- `200 {"status":"done", "model":"nemotron-3.5-transcribe-30b-a4b-nvfp4", "text":"…",
  "words":[{"start":0.48,"end":0.71,"text":"Hello","speaker":"0"}],
  "skipped":[{"start":600.0,"end":900.0,"reason":"loop"}]}`
  — `start`/`end` in seconds from the start of the uploaded window; `speaker` is Nemotron's
  window-local speaker id (a string; same string = same voice within this window only). `words` is
  empty for silence.
- `200 {"status":"failed","error":"model_error"|"timeout"|"upstream_unavailable"}`.

## Lifetime and privacy
A job's audio lives only in memory/temp until the model has read it, and is deleted then; the result
lives only in memory and is deleted on the first `done`/`failed` fetch plus 10 minutes, or 1 hour after
it finished, whichever is first. A restart of the gateway or of the transcription server loses queued jobs (they come back as 404:
the client then keeps the Parakeet transcript). Nothing is written to the gateway's disk.

## Client rules (app side)
- Windows of 20 minutes (ora's `windowSeconds`), sent one at a time; poll honouring Retry-After.
- Any failure, 404 or timeout (no finished window within 30 minutes) keeps the live Parakeet transcript,
  as in ora; partial refinement is not mixed with Parakeet in v1.1.
- The HUD shows refine progress (window n of m) and the meeting is usable (files saved) before it ends.

## v1.1 amendments (2026-12-15, from the app side)
- **Cancel:** `DELETE /v1/refine/jobs/{id}` (same owner rule, 404 otherwise) → `204`. Cancels a queued job,
  abandons a running one (its result is discarded) and frees the key's job slot at once. The app calls it
  when it gives up (timeout, quit).
- **Speaker ids across pieces:** when the server re-runs a window as 5-minute pieces, `speaker` ids must be
  unique per piece (e.g. `"p2/0"`); equal strings within one job's result always mean one voice.
- **Timeout:** the client's 30-minute limit per window counts from the first poll that reports `running`,
  not from the upload (queue time is not counted); queue position is reported while queued.
- **Upload:** the gateway must accept a slow upload of a 40 MiB body (allow at least 15 minutes in total,
  with the 20-second stall limit still applied between reads).
- Poll `Retry-After` is in 1…60 s; when missing the client uses 5 s.

## v1.1 notes from the server side (2026-12-15)
- Speaker ids: `"0"`, `"1"` when the window ran whole; `"p<piece>/<id>"` (e.g. `"p2/0"`) when it was re-run in 5-minute pieces.
- WAV is checked strictly for v1 and v1.1: a data chunk not exactly as long as its header says, or ending in half a sample, is `415 unsupported_audio`.
- Cancel and poll routes share a limit of 60 requests a minute per key (`429` with `Retry-After`).
- `411 length_required` and `408 timeout` apply to refine uploads as to v1.
- A cancelled or timed-out running job still finishes on the transcription server (it can't be interrupted); the next job waits for it.

---

# v1.2: the shared project list

When a meeting starts, the app asks for a title and, optionally, a **project**. The projects come from
one list that everyone with a key shares: the app offers its names as completions, and a name that is
not in it yet is added for everyone. The list is a plain text file on the gateway that the operator
edits by hand (to remove or rename a project): one name per line, blank lines and lines starting with
`#` ignored. The gateway only appends to it. Both routes need a key, like every `/v1/` route. A
gateway that has no projects file configured answers `404 {"error":"not_found"}` on both, and the app
then works from the names it has used itself.

Names are compared without regard to case: `Alpha` and `alpha` are one project, and the spelling that
came first in the file is the one that is listed.

## GET /v1/projects
`200 {"projects":["alpha","beta"]}`, in the file's order, each project once. An edit of the file
shows on the next request. An empty or missing file is `{"projects":[]}`.

## POST /v1/projects
- Body: JSON `{"name":"gamma"}`, at most 1 KiB (`413 {"error":"too_large"}`; `411 length_required`
  without a `Content-Length`). Not JSON, or not an object: `400 {"error":"bad_request"}`.
- The name is trimmed, runs of whitespace inside it become one space, and it is put in Unicode NFC.
  `400 {"error":"invalid_name"}` when it is missing or not a string, empty, longer than 60 characters,
  has a control character (a line break included) or an invisible format character (zero-width
  characters, direction overrides, a byte order mark: Unicode category `Cf`), or starts with `#`.
- Already in the list (in any case): `200 {"projects":[…]}`, and the file is not touched.
- New: one line is appended, `201 {"projects":[…]}` with the new name last.
- The list is full (500 names): `409 {"error":"too_many_projects"}`.

## Both
- Rate limit per key (60 a minute): `429 {"error":"rate_limited"}` with `Retry-After`.
- The file cannot be read or written: `503 {"error":"projects_unavailable"}` with `Retry-After`.
- The names are never logged (they can be the names of clients); the log has the route and the status.

## Client rules (app side)
- Fetch the list when the start prompt opens, with a short timeout; show the last list it got at once
  and replace it when the answer arrives. Offline: the last list.
- A project that is not in the list is shown locally at once and `POST`ed in the background; a `POST`
  that fails is tried again the next time the prompt opens. `400` and `409` are final and not retried.
- The recording never waits for either request.

---

# v1.3: recap jobs

When a meeting's transcript is final, the app asks for a **recap** of it: a short summary, the topics,
the decisions, the open questions and the action items. A language model that the gateway reaches on
a loopback address (the **recap service**, an OpenAI-style chat completions endpoint) writes it, and
the app puts it at the top of the transcript.

The client sends the transcript, never a prompt. The gateway builds the prompt itself, reads the
model's answer as notes of a fixed shape and renders them to Markdown; an answer that is not such notes
is a failed job. What a key gets back is therefore limited to meeting-notes fields of bounded length
(see "The recap").

Jobs are asynchronous, as refine jobs are and for the same reason: the model takes minutes (and may
wait for memory on its server before it starts). A gateway that has no recap service configured
answers `404 {"error":"not_found"}` on all three routes, and the app then leaves the transcript as it is.

## POST /v1/recap/jobs
- Body: JSON, at most 512 KiB (`413 {"error":"too_large"}`; `411 length_required` without a
  `Content-Length`):
```json
{
  "transcript": "[00:00:04] You: Thanks for making the time.\n\n[00:00:07] Speaker 1: Happy to.",
  "title": "Interview with Alex",
  "project": "alpha",
  "language": "it"
}
```
  `transcript` is the speech of the meeting as Markdown or plain text, one paragraph per turn, each
  starting with its time and speaker label. `title`, `project` and `language` are optional; `language`
  is an ISO code for the language of the recap, and without it the recap is written in the language of
  the transcript. Other fields are ignored: no field reaches the model as an instruction.
- Not JSON, not an object, `transcript` missing, not a string or blank, another field that is not a
  string, or a `language` that is not a language code: `400 {"error":"bad_request"}`.
- Per key at most 2 jobs not yet fetched (queued, running or done), and a rate limit on new jobs (4 at
  once, then 12 an hour); beyond either `429 {"error":"rate_limited"}` with `Retry-After`.
- `202 {"job":"<opaque id>","status":"queued"}` with `Retry-After` (seconds until a poll makes sense).

## GET /v1/recap/jobs/{id}
Only the key that created the job may read it; any other key, an unknown or an expired id gets
`404 {"error":"not_found"}`.
- `200 {"status":"queued","position":2}` or `{"status":"running"}`, with `Retry-After`.
- `200 {"status":"done","recap":"<markdown>","truncated":false}`.
- `200 {"status":"failed","error":"model_error"|"timeout"|"upstream_unavailable"}`. `model_error`
  covers a recap service that broke off and an answer that was not usable notes.

## DELETE /v1/recap/jobs/{id}
Same owner rule → `204`. Cancels a queued job and frees the key's place at once. A running job is
abandoned (its result is discarded), but it cannot be interrupted on the recap service, so it goes on
counting toward the key's 2 jobs until the model has answered or timed out. (Refine jobs differ: their
place is free at once.)

## The recap
`recap` is Markdown without a heading of the first or second level, made to sit under a `## Recap`
heading that the client writes:

```markdown
A summary of two to four sentences.

### Topics

**First topic**
- A point
- Another point

### Decisions

- A decision

### Open questions

- A question

### Action items

**Speaker 1**
- [ ] A task

**Unassigned**
- [ ] A task nobody took
```

A section with nothing in it is left out. Every value from the model is on one line, so none can start
a heading, and every one is bounded: the summary at most 800 characters, a topic's title 120, a point,
decision, question or task 300, an owner 60 (a longer value is cut and ends in `…`); at most 12 topics
and 15 entries in each list, points of a topic included. The whole recap is at most 8,000 characters:
notes that render to more lose points, from the topic that has most, until they fit, and fail
(`model_error`) if they still do not. The section headings are in English; what the model wrote is in the transcript's language.
There are no statistics about the speakers.

## Long transcripts
The model is given at most 60,000 characters of transcript (about an hour of talk). Of a longer one the
gateway keeps the start, the middle and the end (35 %, 25 % and 40 % of the room, cut on whole lines),
marks the two gaps, and tells the model that stretches are missing. The result then has
`"truncated": true`, so the client can say that the recap does not cover everything.

## Lifetime and privacy
The transcript lives only in memory, until the recap service has answered or the job is cancelled; the
result lives only in memory and is deleted 10 minutes after its first `done`/`failed` fetch, or 1 hour
after it finished, whichever is first. A restart of the gateway loses every job (they come back as
404). Nothing is written to the gateway's disk, and the log has numbers only (bytes, characters in and
out), never the transcript, the title, the project or the recap.

## Client rules (app side)
- Send the transcript once it will not change any more (after the refinement, or after the meeting when
  there is none); one job per meeting. Poll honouring `Retry-After` (1…60 s; 5 s when missing).
- The gateway gives the model 30 minutes; the client waits a little longer than that from the first
  poll that reports `running`, and cancels (`DELETE`) a job it gives up on.
- Any failure, 404 or timeout leaves the transcript as it is, without a recap and without a dialog.
- The recap goes at the top of the transcript, under `## Recap` and above `## Transcript`; a transcript
  never gets two.
