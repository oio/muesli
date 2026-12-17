# muesli gateway

The service that the muesli app sends meeting audio to. It checks a personal API key,
applies the limits, forwards the audio to a transcription server (an mlx-audio stt-server with
Parakeet) and returns the transcript. After a meeting it also takes **refine jobs** (API v1.1):
windows of the recording that a refine service on the transcription server transcribes again with Nemotron 3.5 Transcribe. It stores no audio and no
transcript on disk. It takes **recap jobs** too (API v1.3): the finished transcript, which a language
model behind it turns into notes for the top of the transcript. It also hands out the app itself: the **release mirror** copies the latest
GitHub release to this Mac and the gateway serves the DMG and the Sparkle feed without a key
(see Downloads). The API is `../docs/gateway-api.md`.

Python standard library only (3.11+).

| File | What it does |
|---|---|
| `muesli_gateway/server.py` | HTTP service, 127.0.0.1 only; settings and their defaults in `Config` |
| `muesli_gateway/keys.py` | key store (hashes only) and the `muesli-keys` command |
| `muesli_gateway/wav.py` | accepts only 16 kHz mono 16-bit PCM WAV; rewrites it before it goes upstream |
| `muesli_gateway/refine.py` | refine jobs: the queue, the one worker, the results, the client of the refine service |
| `muesli_gateway/recap.py` | recap jobs: the prompt, the client of the recap service, the notes as Markdown, the queue |
| `muesli_gateway/limits.py` | per-key rate limit, daily audio cap, requests in work; wrong keys per client address |
| `muesli_gateway/upstream.py` | client of the stt-server; maps failures to 502 / 503 |
| `muesli_gateway/projects.py` | the shared project list: a text file read on change and appended to |
| `muesli_gateway/releases.py` | the names of the release files (`appcast.xml`, `muesli-<version>.dmg`) and how one is opened |
| `muesli_gateway/mirror.py` | the release mirror: latest GitHub release → the folder the gateway serves |
| `bin/` | launchers for the service, `muesli-keys` and `muesli-release-mirror` |

## Deployment

The gateway listens on 127.0.0.1 only (`MUESLI_PORT`, default 8495); put a reverse proxy or a tunnel
with TLS in front of it. It reaches its two upstreams on loopback as well and refuses any other
address: the stt-server at `MUESLI_UPSTREAM_URL` and the refine service at `MUESLI_REFINE_URL`
(defaults in `server.Config`). When they run on another machine, forward a local port to each (an
ssh tunnel, for example), so that audio never crosses a network in clear. Neither upstream is in
this repository: the first is mlx-audio's server, the second a small service that runs Nemotron 3.5
Transcribe on one window (its contract is the client in `muesli_gateway/refine.py`). A third
upstream is optional: the recap service at `MUESLI_RECAP_URL` (see "Recap jobs"), on loopback like
the others.

Run `bin/muesli-gateway` as a service, `bin/muesli-release-mirror` on a timer (every 10 minutes for
oio's gateway), and rotate the two logs. How oio's own gateway at `https://muesli.oio.party` is
deployed (hosts, ports, service names) is in the operator's notes, not in this repository.

## Keys

```
muesli-keys add <name>      # prints the key once, on stdout; hand it over, it is stored nowhere
muesli-keys revoke <name>   # takes effect on the next request, no restart
muesli-keys list            # id, name, created, active or revoked
```

The store is `~/.secrets/muesli-keys.json` (chmod 600). One active key per name. A store that is
missing, not valid, or readable by others lets nobody in.

## Projects (API v1.2)

`MUESLI_PROJECTS_FILE` is the path of the shared project list that the app offers when a meeting
starts (`GET` and `POST /v1/projects`, contract in `docs/gateway-api.md`). Unset or empty, both
routes answer 404. It is a plain UTF-8 text file, one project per line; blank lines and lines that
start with `#` are ignored:

```
# trimmed by hand, 2026
alpha
beta
```

Edit it by hand at any time, with any editor: the gateway reads it again when its modification time,
size or identity changes, with no restart. Removing a line removes the project for everyone (a
person's app drops it the next time its start prompt opens). Reload the file in your editor before
saving: names added while it was open are lost when an old copy is saved over it. The gateway itself only appends: a new
name goes on a line of its own at the end, and nothing that is in the file is rewritten. A missing
file is an empty list; the first add creates it with mode 600, and its folder (mode 700) if needed.
Only the first 256 KiB are read; an add to a file larger than that is refused (`503`) until it is trimmed.
At most 500 names (`projects_max`), 60 characters each, no control or invisible format characters (a line that has one is skipped), compared without regard to case; per key 30
requests at once, then 60 a minute (`projects_burst`, `projects_per_minute`). Names are never logged.

## Limits (defaults; `MUESLI_<NAME>` overrides)

| | |
|---|---|
| body | 25 MiB (`413 too_large`), refused on the Content-Length before the body is read |
| audio | 10 minutes (`413 too_long`) |
| rate per key | 30 at once, then 10 per minute (`429`, `Retry-After`) |
| audio per key | 12 hours in any 24 hours (`429`) |
| in work per key | 2 requests (`429`) |
| upstream, all keys | 2 requests; others wait up to 20 s, then `503` |
| the upstream's answer | 120 s per piece (`502`); audio goes in pieces of at most 300 s |

The limits live in memory: a restart forgets the counts.

### Wrong keys

| `MUESLI_<NAME>` | default | |
|---|---|---|
| `FAILURE_LIMIT` | 10 | different wrong keys from one address that start a block (at most 32) |
| `FAILURE_WINDOW` | 600 | seconds within which they count |
| `FAILURE_BLOCK` | 900 | seconds the block lasts |
| `FAILURE_TRACKED` | 10000 | addresses remembered at most; the one that failed longest ago is dropped first |

The same wrong key sent again counts once, and a missing or empty key is one value, so an app with a
mistyped or revoked key does not block the people who share its address. **A right key always
passes**, also from a blocked address. While blocked, a request from the address with a wrong or
missing key gets `429 too_many_failures` with `Retry-After` instead of `401`, and at most 1 s of its
body is taken. Requests during a block do not lengthen it. A right key from an address that is not
blocked clears its count. The download routes are neither counted nor blocked.

The limit is narrow: a flood that repeats one key, or sends none, is never blocked, and neither is
a flood from many addresses. It is not there against guessing (keys are 256 bits).

The address is Cloudflare's `CF-Connecting-IP` header, believed only when the TCP peer is loopback.
Without one valid header, requests share a single bucket. An IPv6 client is counted as its /64.
People behind one public address share a count. **A proxy other than Cloudflare's must set this
header itself and overwrite what the client sent**, or a client can pick its own address.

**The daily audio cap is best-effort, not a budget.** It is checked against the audio already
finished, and a request's own length is added only when it succeeds: the request that crosses the
cap is still served (by at most one live chunk, or two refine windows, about 41 minutes), work
running at the same time is not counted yet, and a restart of the gateway resets it. It is there
to stop a runaway client, not to meter anyone. The same goes for the rate limits.

**WAV files are checked strictly.** The data chunk must hold exactly the bytes its header
declares, in whole samples; a cut-off file or a header that was never filled in gets
`415 unsupported_audio`. Nothing is repaired (the only client is the muesli app).

## Refine jobs (API v1.1)

`POST /v1/refine/jobs` takes one window (at most 1,230 s, 40 MiB) and answers `202` with a job id;
`GET /v1/refine/jobs/{id}` gives `queued` (with its position), `running`, `done` (words with times
and speaker ids) or `failed`; `DELETE` cancels. Jobs of all keys wait in one queue and go to the
refine service one at a time. Measured on oio's server (an Apple Silicon Mac, 2026-12-15): a
19.5-minute window takes about 2 minutes; the first job after 5 idle minutes also loads the model.

| | |
|---|---|
| jobs per key | 2 not yet fetched: queued, running or finished (`429`, `Retry-After: 30`) |
| upload | 20 minutes in total, 20 s without a byte ends it (`408`) |
| the refine service's answer | 30 minutes per window, then the job is `failed` / `timeout` |
| poll | `Retry-After: 10`; 60 polls a minute per key, then `429` |
| result | deleted 10 minutes after its first fetch, or 1 hour after it finished, or at `DELETE` |
| refine service down, tunnel down or model not fetched | `503` at submit, `Retry-After: 60` |

A job's samples are dropped once the refine service has answered (or at `DELETE`); results exist only in memory,
so a restart of the gateway forgets every job (the client gets `404` and keeps its Parakeet
transcript). A running job that is cancelled or times out cannot be stopped on the server: it finishes
there, the answer is thrown away, and the next job waits for the service.

## Recap jobs (API v1.3)

`MUESLI_RECAP_URL` is the chat completions URL of the recap service, for example
`http://127.0.0.1:9000/v1/chat/completions`: any server that speaks the OpenAI chat completions
protocol and runs a model that can follow the prompt in `muesli_gateway/recap.py`. It must be http on
loopback, like the other upstreams (forward a port when the model runs elsewhere). Unset or empty, the
recap routes answer 404 and the app writes transcripts without a recap. `MUESLI_RECAP_MODEL` is the
model name sent with each request (default `recap`).

`POST /v1/recap/jobs` takes a transcript as JSON and answers `202` with a job id; `GET` and `DELETE`
on `/v1/recap/jobs/{id}` work as for refine jobs. Jobs of all keys wait in one queue and go to the
recap service one at a time.

**The gateway writes the prompt.** A request holds a transcript, a title and a project, and nothing in
it is passed on as an instruction; the model's answer must be the notes' JSON, which the gateway
checks, cuts to bounded lengths and renders to Markdown itself. So the output is limited to
meeting-notes fields of bounded length; the gateway does not judge what the notes say. The
prompt follows the summary prompt of Parley (github.com/SakethKanchi/parley), without its title and
without talk-time statistics; Parley's licence notice is in `THIRD_PARTY.md`.

What the gateway expects of the recap service: `200` with a chat completion as JSON. Blank bytes
before the JSON are fine (a service may answer at once and keep the connection alive with them while
the model works). A connection that is cut, an HTTP error, or an answer that is not a completion is a
failed job; `<think>…</think>` blocks and code fences around the JSON are taken off.

| | |
|---|---|
| body | 512 KiB (`413`), refused on the Content-Length (`recap_max_body`) |
| jobs per key | 2 not yet fetched (`429`, `Retry-After: 30`; `recap_key_jobs`) |
| new jobs per key | 4 at once, then 12 an hour (`429`; `recap_burst`, `recap_per_minute`) |
| transcript given to the model | 60,000 characters (`recap_max_chars`); of a longer one the start, the middle and the end (35/25/40 %), and the result says `truncated` |
| the model's answer | 4,096 tokens (`recap_max_tokens`) |
| the recap | summary 800 characters, topic title 120, a point, decision, question or task 300, owner 60 (cut with `…`); 12 topics, 15 entries per list; 8,000 characters of Markdown in all (points are dropped until it fits, else the job fails) |
| the recap service's answer | 30 minutes in all (`recap_timeout`), 2 minutes without a byte (`recap_silence`), then `failed` / `timeout` |
| poll | `Retry-After: 10`; polls share the refine jobs' 60 a minute per key |
| result | as for refine jobs: deleted 10 minutes after its first fetch, 1 hour after it finished, or at `DELETE` |

A long transcript is sampled rather than summarized in parts: one model run per meeting keeps the
queue short (the recap service runs one recap at a time and may have to load the model for each), and
the end of a meeting, where things get summed up and handed out, is kept in full weight. The cost is
that what was said only in a left-out stretch is not in the recap; raise `recap_max_chars` if the
model and its server can take more.

A failed job is not tried again by the gateway. A recap cannot be interrupted: after a timeout the
gateway closes its connection and sends the next job, and a job cancelled while it runs keeps the one
worker until the recap service has answered. Such a job therefore goes on counting toward its key's 2
jobs until then (unlike a refine job, whose place is free at once), so that submitting and cancelling
in a loop cannot hold the worker for everyone else.

## Downloads

People and Sparkle get the app from the gateway, which serves only releases that passed the
mirror's checks.

**Mirror** (`bin/muesli-release-mirror`, settings `MUESLI_MIRROR_<NAME>`, defaults in
`mirror.Settings`). Each run asks `gh release view -R oio/muesli` for the latest release that is
not a draft or a prerelease. It must hold exactly one `muesli-<version>.dmg` and `appcast.xml`. If
that upload is not the one already mirrored, it is checked, in this order (`why` is in the log):

| Check | Fails as |
|---|---|
| `MUESLI_MIRROR_TEAM_ID` is set (10 characters: the Apple team that signs muesli) | `error`, nothing is asked or downloaded |
| the tag is `v<version>` of the DMG's name (`mirror.check_tag`: the one function for rules about which tag may be a release) | `rejected`, `why: tag`; not downloaded |
| who may release (also `check_tag`; below): on GitHub the tag is annotated, carries its own name, is on a commit, is `verified`, is signed with an SSH key in `MUESLI_MIRROR_TAG_KEYS`, by an account in `MUESLI_MIRROR_TAG_SIGNERS` | `rejected`, `tag: not found` / `not annotated` / `named otherwise` / `not on a commit` / `MUESLI_MIRROR_TAG_KEYS is not set` (or `…SIGNERS`) / `not verified (<GitHub's reason>)` / `not an SSH signature` / `unknown key SHA256:…` / `unknown signer` / `signer <login>`; not downloaded. GitHub not answering: `error`, asked again on the next run |
| the DMG is at most 200 MiB (`max_dmg`) and the appcast at most 1 MiB, by the sizes GitHub gives | `rejected`, `too large`; not downloaded |
| after the download: each file has the size (and the sha256, when GitHub gives one) of its asset | `download_failed`, tried again on the next run |
| a DMG name that was served before has the same sha256 as then (`mirrored.json`) | `rejected`, `version reused` |
| `hdiutil verify`; `codesign --verify --strict -R=…`: signed with a Developer ID Application certificate of that team; `spctl --assess` (Gatekeeper: notarized; `MUESLI_MIRROR_GATEKEEPER=0` skips this one) | `rejected`, `hdiutil` / `codesign` / `spctl` |
| the image, mounted read-only on a temp folder for the check, holds `muesli.app`, and `codesign --verify --deep --strict -R=…` accepts it: same team, identifier `studio.oio.muesli` (`bundle_id`) | `rejected`, `mount` / `no app` / `app codesign` |
| the appcast is exactly the feed `scripts/appcast.sh` writes for this DMG (below) | `rejected`, `appcast: <what>` |

The tag check asks GitHub three things through `gh api`: the ref (`git/ref/tags/<tag>`, which must
point at a tag object: a lightweight tag points at a commit), the tag object by its hash
(`git/tags/<sha>`: name, target and GitHub's `verification`), and, by the same hash, the account
GitHub finds for the tagger's email (GraphQL `tagger.user.login`). `verified` means the signature
is valid and its key is a signing key of the account that has the tagger's email as a verified one,
so with it that login is the signer. The key is read from the signature itself (an SSH signature
carries the public key) and compared, as the `SHA256:…` fingerprint `ssh-keygen -l` prints, with
`MUESLI_MIRROR_TAG_KEYS`: a key that someone adds to the signer's GitHub account is still not a
release key. Both lists are separated by commas or spaces; while either is empty every new release
is refused, and what is being served stays. `MUESLI_MIRROR_TAG_GRANDFATHERED` lists tags from
before this rule as `<tag>=<sha of the tag object>` (v1.0.1); such a tag passes only while it is
that object. `release.json` records `tag_sha`, `commit`, and `signer` and `key` (or
`grandfathered`). A refused tag is not remembered: it is asked about again on every run, since a tag
can change while the files stay the same. The mirror does not verify the signature itself; it relies
on GitHub's `verified` for that. `muesli-release-mirror --check-tag <tag>` runs only this check (the
release workflow does, before it builds).

The feed check (`mirror.check_appcast`) is a shape check, element for element: UTF-8 with the
declaration the script writes; no DOCTYPE, entity, comment, CDATA or processing instruction; `rss` >
one `channel` (title, link, description, language, `sparkle:bundleIdentifier` = `studio.oio.muesli`)
> one `item` (title, pubDate, `sparkle:version`, `sparkle:shortVersionString` = the DMG's version,
`sparkle:minimumSystemVersion`) > one `enclosure` whose `url` is exactly
`https://muesli.oio.party/download/muesli-<version>.dmg`, whose `length` is the DMG's size, with a
`type` and a `sparkle:edSignature` and nothing else. Any other element or attribute is refused, so a
feed cannot carry an `informationalUpdate`, a `link`, release notes, a second item or a second
enclosure. The feed must end in the signature block of Sparkle's `sign_update`, naming the feed's
length (`MUESLI_MIRROR_SIGNED_FEED=0` accepts a feed without the block and without the bundle
identifier: the shape 1.0.1 was released with). The mirror does not verify the two ed25519
signatures (the standard library cannot): the release workflow does before it publishes, and every
installed copy does. It serves the feed byte for byte, so the signature stays valid.
`muesli-release-mirror --check <appcast.xml> <dmg>` runs only this check on two local files; the
release workflow calls it before publishing.

A rejected upload is remembered (`rejected.json`) and not downloaded again for 6 hours, unless the
release changes. Only after the checks is the release switched in:

```
~/Library/Application Support/muesli-releases/
  current -> versions/1.0.1-ab12cd34      a link, replaced with one rename
  versions/1.0.1-ab12cd34/appcast.xml
                          muesli-1.0.1.dmg
                          muesli-1.0.0.dmg   older versions, hard links: at most 3 DMGs in all
                          release.json       what was mirrored; never served
  mirrored.json                              {DMG name: sha256} of every DMG ever served; never served
```

A request sees the old folder or the new one, never a mix, and a download that already began is
read to its end. The folder before the current one stays on disk, older ones are removed. DMGs of
a *higher* version than the release are dropped, so `/download/latest` is always the release that
GitHub calls latest. To go back by hand: delete the bad release on GitHub; the next run mirrors the
one before it, if that one still passes the checks (1.0.1 does not: its feed is not signed), and
purge Cloudflare's cache for `/download/*` (`../docs/releasing.md`, "Pulling a release").

**A version is one file, for ever.** Cloudflare keeps a DMG for a day under its name alone, and
Sparkle checks the bytes against the feed. So the mirror refuses a DMG name it has served before
with other bytes (`version reused`), also after that DMG has left the folder: a rebuilt release
needs a higher version. `mirrored.json` is that memory; a DMG that is being served but not yet
listed there is added on the next run that sees a new upload.

**Routes** (no key, `GET` and `HEAD` only, folder from `MUESLI_RELEASE_DIR`; empty: all `404`):

| Route | Answer |
|---|---|
| `/appcast.xml` | the feed, `application/xml`, `Cache-Control: public, max-age=300` |
| `/download/muesli-<version>.dmg` | the DMG, `application/x-apple-diskimage`, `Cache-Control: public, max-age=86400, immutable`, single `Range` requests (`206`, `416`) |
| `/download/latest` | `302` to the highest version, `max-age=300` |
| `/download/…?…` | `404`, `no-store`: any request under `/download/` with a `?` |

The path is not decoded and has to be exactly one of those names (`releases.DMG`); the file is
opened without following a link. A query is refused on the download routes because Cloudflare
caches each query string as a file of its own: `/download/muesli-1.0.1.dmg?<anything new>` would
make the gateway send the whole DMG each time. Sparkle and browsers never add one. The appcast (under
a kilobyte, not cached by Cloudflare) may have one. These requests take none of the per-key limits. Their own bounds:
8 DMGs being sent at once (`download_concurrency`, then `503 busy` with `Retry-After: 10`), one
hour per download (`download_timeout`), and a reader that takes nothing for 20 s is dropped
(`socket_timeout`). A DMG is `immutable` (the mirror never serves other bytes under its name) and
cached for a day (`dmg_max_age`), so a release that is pulled stays on Cloudflare's edge until its
cache is purged or the day is over.

## Logs

One JSON object per line on stdout (send it to a file, `gateway.log`, when deployed).
Never audio, transcript text, a recap, a meeting title, a project name, a key, a job id, a path or a query. These are all the lines there are
(`tests.test_refine.PrivacyTest` and `tests.test_recap.PrivacyTest` hold the request and job lines to this list):

| Line | Fields |
|---|---|
| start (once) | `ts`, `event: "start"`, `port`, `upstream`, `refine` (the two loopback tunnel URLs), `rate_per_minute`, `rate_burst`, `daily_audio`, `concurrency`, `refine_key_jobs`, `recap` (true when a recap service is configured) |
| request (one per request) | `ts`, `status` (499: the client went away), `ms`, `key` (key id, `-` when none was accepted), `route` (`transcribe`, `health`, `refine_submit`, `refine_get`, `refine_cancel`, `recap_submit`, `recap_get`, `recap_cancel`, `projects_list`, `projects_add`, `appcast`, `download`, `download_latest`, `other`), `bytes`, `audio_s`, and on 502/503 `why` (the kind of failure, such as `HTTP 500`, `timed out`, `no connection: ConnectionRefusedError`; never the upstream's words; on a 503 of the project routes the class name of the file error). On the download routes also `sent` (bytes of the file sent), and `why: "timeout"` when a download was cut at `download_timeout` |
| refine job (one per job that ran) | `ts`, `event: "refine_job"`, `key`, `result` (`done`, `failed`, `cancelled`), `error` (`""`, `model_error`, `timeout`, `upstream_unavailable`), `why` (as above), `audio_s`, `ms` |
| recap job (one per job that ran) | `ts`, `event: "recap_job"`, `key`, `result`, `error` (as for a refine job), `why` (as above, or `cut`, `bad answer: no_json` / `bad_json` / `empty` / `too_long`, `bad reply: <class name>`), `chars` (of the transcript), `recap_chars`, `truncated`, `ms` |
| key store problem | `ts`, `event: "key_store_error"`, `why` |
| address blocked (once per block) | `ts`, `event: "blocked"`, `client` (12 hex digits of a hash of the address, salted anew at each start), `seconds` |
| handler error | `ts`, `event: "handler_error"`, `kind` (the exception's class name) |

The mirror writes its own log (`release-mirror.log` when deployed), one line per run: `ts`,
`event: "mirror"`, `result` (`no_release`, `same`, `mirrored`, `incomplete`, `download_failed`,
`rejected`, `rejected_before`, `busy`, `error`), and where they apply `tag`, `dmg`, `bytes`, `kept`
(older DMGs kept), `why` (the check that failed, as in the table under Downloads, or the first line
`gh` wrote).

Rotation is the deployment's job (oio's: daily, a log over 5 MiB is compressed and emptied, 5
copies of each are kept, none older than 90 days, all mode 600).

## Tests

One module at a time, from this folder:

```
python3 -B -m unittest tests.test_keys
python3 -B -m unittest tests.test_wav
python3 -B -m unittest tests.test_limits
python3 -B -m unittest tests.test_failures
python3 -B -m unittest tests.test_upstream
python3 -B -m unittest tests.test_server
python3 -B -m unittest tests.test_refine
python3 -B -m unittest tests.test_recap
python3 -B -m unittest tests.test_projects
python3 -B -m unittest tests.test_downloads
python3 -B -m unittest tests.test_mirror
python3 -B -m unittest tests.test_appcast_script
python3 -B -m unittest tests.test_build_number
```

They use temp folders, spare loopback ports, a fake stt-server, a fake refine service and a fake recap service (Python
3.11 or newer: on 3.9 a timeout is not told apart from other failures); `tests/fixtures/parakeet-reply.ndjson`
is a reply recorded from a real stt-server (a test phrase spoken by `say`). The mirror tests use a fake `gh`
and fake `hdiutil` / `codesign` / `spctl`, written into a temp folder. `test_appcast_script` runs
the real `../scripts/appcast.sh` with Sparkle's `sign_update` and a key pair made for the test, and
gives the signed feed to the mirror's check, to Sparkle's own verifier and to
`../scripts/verify-update-signature.swift`; it needs macOS, swift and a build of the app
(`build-release/` or `build/`, for `sign_update`) and is skipped without them. `test_build_number`
runs `../scripts/build-number.sh` in a temp repository.

## By hand

```
ssh -N -L 127.0.0.1:18496:127.0.0.1:<stt-server port> <user>@<transcription server> &   # or run the stt-server locally
MUESLI_PORT=18495 MUESLI_UPSTREAM_URL=http://127.0.0.1:18496 MUESLI_KEYS_FILE=/tmp/x/keys.json bin/muesli-gateway &
KEY=$(bin/muesli-keys --store /tmp/x/keys.json add tester)
curl -H "Authorization: Bearer $KEY" -H 'Content-Type: audio/wav' --data-binary @x.wav http://127.0.0.1:18495/v1/transcribe
```
