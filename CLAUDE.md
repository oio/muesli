# CLAUDE.md

Guidance for coding agents working in this repository. The Swift sources are the source of truth; if
this file and the code disagree, trust the code and fix this file.

## Project

`muesli` is a macOS menu-bar app (`LSUIElement = YES`, no Dock icon) that records meetings and writes a
transcript. It captures the microphone and the system audio output as two separate channels, cuts each
into speech chunks, sends the chunks to the muesli gateway for transcription, and writes a markdown
transcript, an audio file and screenshots into a per-meeting folder on the user's Mac. After the meeting
the recording is transcribed again with Nemotron, also through the gateway, and that transcript replaces
the live one; then a language model behind the gateway writes a recap that goes at the top of the
transcript. It is made for the oio team; anyone can build it and point it at a gateway of their own
(`gateway/`).

muesli is a fork of ora. It keeps only ora's meeting recording and transcription; everything else was
removed (see "Deliberately not in the app"). It follows ora up to ora commit 941a6a2 (meeting folders,
mic control queue, Nemotron refinement), adapted: no export to a notes app, no local model. The names differ everywhere (bundle id `studio.oio.muesli`,
log subsystem `studio.oio.muesli`, tap device `muesli-audio-tap`, default folder
`~/Documents/muesli-meetings`), so muesli and ora can run side by side.

Transcription is not local. Nothing is transcribed on the Mac and no speech-to-text model is downloaded:
Parakeet (live) and Nemotron (after the meeting) both run on a transcription server behind the gateway. The only model
that runs locally is the Sortformer speaker-diarization model.

Decisions that shape the code:

- Transcripts and audio stay only on each person's Mac. There is no shared store and no export.
- There is no recording or consent notice in the app. People handle consent themselves.
- Releases are signed and notarized with oio's Developer ID (see `docs/signing.md`). The pbxproj has
  no development team, so a plain Xcode build never signs with anyone's team.
- The code lives on GitHub, `oio/muesli`. A pushed tag `vX.Y.Z`, signed with the release key, is
  released by GitHub Actions, and installed copies update themselves with Sparkle from `muesli.oio.party`
  (see `docs/releasing.md`).

## Build, test, install

The project lives entirely in `muesli.xcodeproj`. There is no workspace and no `Package.swift` at the
root; the two SPM dependencies are declared in the pbxproj. Use `xcodebuild`, not `swift build`.

```
xcodebuild -project muesli.xcodeproj -scheme muesli -configuration Debug -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project muesli.xcodeproj -scheme muesli -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO test -only-testing:muesliTests
```

- The first two commands skip signing and are the compile check and the unit tests.
- Release: a pushed tag `vX.Y.Z` runs `.github/workflows/release.yml`, which runs `scripts/release.sh` on a GitHub runner and publishes the DMG and `appcast.xml` (`docs/releasing.md`). By hand: `scripts/release.sh --adhoc` builds `dist/muesli-<version>.dmg` (test); `scripts/release.sh` signs and notarizes with the Developer ID (needs env vars, see `docs/signing.md`). Install guide: `docs/install.md`. There is no `install.sh`; for a local run use the Debug build or the ad-hoc DMG. A stable developer signature is what lets macOS keep the Microphone, System Audio and Screen
  Recording grants across rebuilds; use a signed build for any manual test that involves permissions.
- Tests use Swift Testing (`import Testing`, `@Test`), not XCTest. The `muesliTests` target is hosted in
  the app (`TEST_HOST` is the muesli binary), and the shared scheme `muesli` runs it.
- `AppDelegate.applicationDidFinishLaunching` returns early when an XCTest environment variable is set
  (`XCTestConfigurationFilePath`, `XCTestBundlePath`, `XCTestSessionIdentifier`), so a test run does not
  create the status item, the HUD, or the speaker model. Keep that guard first in the method.
- Swift Testing runs tests in parallel. `muesliTests/GatewayStub.swift` (a `URLProtocol` fake) therefore
  keeps one reply script and one request log per host, and every test uses its own made-up host.
- Stores take their storage by injection (`VocabStore(defaults:)`, `GatewaySettings(defaults:secrets:)`).
  Tests pass a throwaway `UserDefaults` suite and `InMemorySecretStore`, never `.standard` or the login
  Keychain.
- MLX compiles Metal shaders. If a build fails with "cannot execute tool 'metal'", run
  `xcodebuild -downloadComponent MetalToolchain` once on that machine.
- `Package.resolved` pins mlx-swift 0.31.4 and mlx-swift-lm 3.31.4 (a transitive dependency of
  `mlx-audio-swift`). ora pins 0.32.3 / 3.32.3, but mlx-swift 0.32.3 needs Swift tools 6.3 (Xcode 26.4)
  and does not resolve on Xcode 26.3. If resolution fails with "is using Swift tools version 6.3.0",
  a stale pin is cached: delete `build/SourcePackages` and build again.
- Sparkle comes as a binary that Xcode downloads from GitHub. On a Mac whose keychain has a github.com
  login and nobody at the screen (a build machine reached over ssh), that download waits forever on a keychain prompt:
  xcodebuild sits at "Resolve Package Graph" with an empty
  `<derived data>/SourcePackages/artifacts/sparkle/Sparkle/`. Stop it, download the zip named in
  `SourcePackages/checkouts/Sparkle/Package.swift` with curl, check its sha256 against the `checksum`
  there, and copy it to `~/Library/Caches/org.swift.swiftpm/artifacts/` under the URL with every
  character that is not a letter or digit replaced by `_`
  (`https___github_com_sparkle_project_Sparkle_releases_download_2_11_0_Sparkle_for_Swift_Package_Manager_zip`).
  The next build takes it from there. GitHub's runners are not affected.

## Project layout quirks

- **Synchronized folders.** `muesli/` and `muesliTests/` are `PBXFileSystemSynchronizedRootGroup`s. A
  file dropped into either folder is added to its target automatically. Do not edit `project.pbxproj` to
  register source files; edit it only for dependencies, build settings and paths.
- **SPM dependencies.** Two package references. `Blaizzy/mlx-audio-swift`, pinned to a revision; products
  linked: `MLXAudioVAD` (Sortformer) and `MLXAudioCore`; no LLM or STT products are linked. And
  `sparkle-project/Sparkle` (2.11.0 up to the next major; `Package.resolved` pins the exact version),
  product `Sparkle`, the updater.
- **Entitlements** (`muesli/muesli.entitlements`): the App Sandbox is off, `network.client` is set (the
  gateway and the speaker-model download), and the hardened runtime is on in the build settings.
- **Info.plist** is generated (`GENERATE_INFOPLIST_FILE = YES`) on top of the checked-in base file
  `Config/muesli-Info.plist`. Keep `NSAudioCaptureUsageDescription` in the base file: in ora, Xcode
  dropped that key when it existed only as an `INFOPLIST_KEY_*` setting. The base file also sets
  `NSAllowsLocalNetworking`, which is what allows a plain-http gateway on loopback during development.
  It also holds the Sparkle keys: `SUFeedURL`, `SUPublicEDKey`, `SUEnableAutomaticChecks` and
  `SUScheduledCheckInterval` (6 hours).
  `LSUIElement` and `NSMicrophoneUsageDescription` are build settings.
- **Deployment target**: macOS 15.0.
- **Signing**: the pbxproj has `CODE_SIGN_STYLE = Automatic` and an empty `DEVELOPMENT_TEAM`; release signing is done by `scripts/release.sh`, which also re-signs the four helpers inside `Sparkle.framework` (`docs/signing.md`).

## App structure

- `muesliApp.swift` is the `@main` entry; it only installs `AppDelegate`.
- `AppDelegate` owns the `NSStatusItem`, the menu, the lazily created Settings window (SwiftUI
  `ContentView` in an `NSWindow`), and the `AppModel`.
- `AppModel` (`@MainActor @Observable`) is the one model object. It holds `AudioDevicesObserver`,
  `VocabStore`, `GatewaySettings`, the `GatewayClient`, the pinned input device (`inputDeviceUID`), and
  the lazy `MeetingSession`. `meeting` is `@ObservationIgnored` because the `@Observable` macro cannot
  rewrite a `lazy` property. Views read the model from `@Environment(AppModel.self)`.
- `AppModel.warmUp()` runs at launch: it shows "muesli ready" or a hint to set the gateway, then loads
  the speaker model in the background.
- `AppUpdater` (owned by `AppDelegate`) wraps Sparkle's `SPUStandardUpdaterController`; see "Updates".

Menu, in order: **Start Meeting Recording** (becomes **Stop Meeting (mm:ss)** while recording and a
disabled **Finalizing Meeting…** while finalizing), **Show Meeting HUD** (visible only while recording
with the HUD minimized), **Take Screenshot (⇧⌘7)** (enabled only while recording; the title shows the
current hotkey), **System Audio Privacy…** (opens the Screen & System Audio Recording pane),
**Settings…**, **Launch at Login**, **Check for Updates…** (becomes **Install Update (x.y.z)…** once a
scheduled check has found one; greyed out when the build has no updater), **Quit muesli**.

- The menu auto-enables items, so a plain `isEnabled = false` does not stick; disabled states are
  answered in `validateMenuItem`.
- Titles and the Launch at Login checkmark are refreshed in `menuNeedsUpdate`. The login state belongs
  to the OS (`SMAppService.mainApp` in `LoginItem`), not to UserDefaults.
- The status icon is a spoon drawn in `StatusIcon.swift` (SF Symbols has none; a template image),
  with a dot added while a meeting is starting, recording or finalizing.
- Starting a meeting without a configured gateway shows a HUD message and opens Settings instead of
  recording.
- Quitting during a meeting is deferred: `applicationShouldTerminate` stops and finalizes the meeting
  first and then lets the app terminate. Sparkle's "Install and Relaunch" quits the app the same way,
  so it goes through this too.

## Updates

`AppUpdater.swift` holds everything. Release side: `docs/releasing.md`.

- The updater is created in `applicationDidFinishLaunching` after the XCTest guard. It starts Sparkle
  only in a Release build whose Info.plist has a real `SUPublicEDKey` (32 bytes of base64, not the
  placeholder `__SPARKLE_PUBLIC_KEY__`) and an https `SUFeedURL`. Otherwise `isAvailable` is false and
  the menu item is greyed out. Debug builds are excluded with `#if DEBUG`: their version is 1.0 (1), so
  they would be offered every release.
- `UpdatePolicy` has the decisions as pure functions (key and feed checks, `mayCheck`, the menu title);
  `AppUpdaterTests` covers them and checks the built Info.plist. The Sparkle calls themselves are not
  unit-tested.
- `SPUUpdaterDelegate.updater(_:mayPerform:)` refuses a scheduled check while a meeting is active
  (`meeting.isActive`), so no update window comes up during one. A check from the menu always runs.
- Updates install silently (`SUAutomaticallyUpdate`): Sparkle downloads in the background, and
  `updater(_:willInstallUpdateOnQuit:immediateInstallationBlock:)` hands the install to `DeferredInstall`,
  which runs it after `idlePollsNeeded` idle polls in a row (5 s timer; busy = `UpdatePolicy.blocker`:
  a meeting, the open start prompt, a start just committed, refining, recapping, or Settings in use).
  `shouldPostponeRelaunchForUpdate` re-checks right before the relaunch.
- **A meeting start and a relaunch exclude each other** (`RelaunchGate`, main actor). Return in the start
  prompt reserves the start at once (`reserveStart`, released when `MeetingSession.start` returns), and a
  reserved start or the open prompt blocks every relaunch, also "Restart to Update" (only Settings does
  not hold that one back). Letting an install go is the approval (`DeferredInstall.start`, a
  `shouldPostponeRelaunchForUpdate` that returns false, `willInstallUpdate`): from then on Start only
  shows "updating muesli…", because Sparkle asks the app to quit some time later and does not ask its
  delegate again when it resumes a postponed install. Refusing starts ends when Sparkle reports an error
  (`didAbortWithError`), when the relaunch is postponed after all, or after `approvalLifetime` (120 s on
  the system's uptime) without a quit, so a stuck install cannot refuse meetings for good.
- **An update's quit never cuts anything off, however late it arrives.** That limit is not the safety;
  `RelaunchGate.terminationAnswer` is. Once a relaunch was approved in this run (`relaunchEverApproved`,
  never cleared), a quit that finds muesli busy (anything in `UpdatePolicy.blocker` but Settings) and is
  neither Quit from muesli's menu nor a logout, restart or shutdown is answered `.terminateCancel` in
  `applicationShouldTerminate`, and `UpdateQuitDeferral` quits muesli once it is idle. A logout,
  restart or shutdown is recognised by `UpdatePolicy.isSystemShutdown(quitEvent:)`: the quit event's
  `kAEQuitReason` (a parameter per `AERegistry.h`; read as an attribute too) is one of the six
  documented codes. Sparkle's installer sends an Apple quit event
  for exactly this reason and then waits for the app to exit without a time limit
  (`InstallerProgressAppController.sendTerminationSignal`, `AppInstaller` `listenForTerminationWithCompletion`),
  so the update is installed and muesli relaunched at that later quit. After the relaunch,
  `noteLaunch` compares `CFBundleShortVersionString` with `lastLaunchedVersion` and shows
  "muesli has been updated!" once (test pairs must differ in the short version, not only the build).
- muesli has no Dock icon, so Sparkle's window for a scheduled find can open behind other windows.
  `AppUpdater` is the `SPUStandardUserDriverDelegate` with `supportsGentleScheduledUpdateReminders`:
  it shows one HUD line and renames the menu item; choosing it activates the app and brings Sparkle's
  window forward. `pendingVersion` is cleared in `standardUserDriverWillFinishUpdateSession`.
- Sparkle calls its delegates on the main thread; the delegate methods are `nonisolated` and hop with
  `MainActor.assumeIsolated`, like `menuNeedsUpdate`.
- The app is not sandboxed, so Sparkle's XPC services are not used at run time, but they are in the
  bundle and must be signed (`scripts/release.sh`).

## Settings and the Keychain

The Settings window (`ContentView.swift`) has five sections:

- **Gateway**: URL, API key, and **Test connection** (`GET /v1/health`) with a status row.
- **Microphone**: input device picker (system default or a pinned device) and a refresh button.
- **Meetings**: destination folder, **Keep audio recording (.m4a)**, **Refine transcript with
  Nemotron after the meeting** and **Add a recap at the top of the transcript**.
- **Screenshots**: the hotkey recorder (`ShortcutRecorder`) and, when registration failed, the reason.
- **Vocabulary**: rule count and the editor sheet (`VocabularyEditor`).

Storage:

| What | Where |
|---|---|
| Gateway URL | UserDefaults `gatewayURL` |
| API key | Keychain only: generic password, service `studio.oio.muesli.gateway`, account `api-key` |
| Pinned input device | UserDefaults `inputDeviceUID` (absent = follow the system default) |
| Meetings folder | UserDefaults `meetingsFolder` (default `~/Documents/muesli-meetings`) |
| Keep audio | UserDefaults `meetingKeepAudio` (default on) |
| Nemotron refinement | UserDefaults `meetingRefineWithNemotron` (default on) |
| Recap | UserDefaults `meetingRecap` (default on) |
| Screenshot hotkey | UserDefaults `screenshotShortcut` (JSON: key code + Carbon modifiers; default ⇧⌘7) |
| Vocabulary rules | UserDefaults `vocabRules` (JSON) |
| Project list | UserDefaults `projectList` (the gateway's last list) and `projectPending` (names not yet accepted) |

Rules for the API key:

- The key is the one secret muesli has. It never goes to UserDefaults and never into a log line.
  `GatewaySettings` reads it from the `SecretStore` once at init and holds it in memory.
- `SecretStore` is a protocol so tests can use `InMemorySecretStore`. `KeychainSecretStore` is the real
  one. Writing an empty value deletes the item.
- The key field in Settings edits a local draft. The draft is written through `setAPIKey` on submit, on
  focus loss, on Test connection, and when the view disappears, so a half-typed key is never stored or
  sent. `AppDelegate.clearSettingsWindow` ends editing before dropping the window for the same reason.
- If the Keychain refuses the write, the key is kept in memory until quit and Settings says so
  (`keySaveError`).
- Changing the URL or the key resets the status to unknown and calls `onChange`. A passing Test
  connection calls `onChange` too. `AppModel` wires `onChange` to `MeetingSession.gatewaySettingsChanged`,
  which resets the circuit (see below).
- `testConnection` ignores a result that arrives after the user edited the fields.

URL validation (`GatewayConfig.validatedURL`): `https` is required. Plain `http` is accepted only for the
loopback hosts `localhost`, `127.0.0.1` and `::1`, because the key travels in a header and must not cross
a network in clear. `GatewayConfig` is nil when the URL is unusable or the key is empty, and
`GatewaySettings.isConfigured` follows it.

## Gateway client

The contract is `docs/gateway-api.md` (v1 for live transcription, v1.1 for the refine jobs, v1.2 for the shared project list, v1.3 for the recap jobs). The gateway service itself lives in `gateway/`. The gateway
checks the personal API key and forwards the audio to a transcription server; the app only
ever talks to the gateway. Never put a key in the repo, and no host name other than the public default
`https://muesli.oio.party`. How oio's gateway is deployed is in the operator's notes, outside this
repository; nothing here should name its machines, ports or accounts.

`GatewayClient.swift`:

- `GatewayClient.transcribe(wav:language:config:policy:)` does `POST /v1/transcribe` with
  `Content-Type: audio/wav` and `Authorization: Bearer <key>`. The body is a 16 kHz mono 16-bit PCM WAV
  built by `WAVEncoder.mono16`. The 200 body is decoded to `GatewayTranscript` (`[AlignedSentence]` plus
  the `model` name). Sentence times are seconds from the start of the uploaded chunk. A body with text
  but no sentences becomes one sentence spanning the chunk; silence is an empty list.
- `GatewayClient.health(config:)` does `GET /v1/health` with a 15 s timeout and is never retried.
- `GatewayClient.projects(config:)` / `addProject(name:config:)` do `GET`/`POST /v1/projects` (5 s
  timeout). `ProjectStore` (`ProjectList.swift`) keeps the cached list and the pending names; the
  name rules in `ProjectNames` match the gateway's.
- The `URLSession` is ephemeral with no cache, no cookies and no credential storage.
- `session` and `sleep` are injectable so tests run against the stub without waiting out real backoff.
- `createRefineJob(wav:language:config:)` does `POST /v1/refine/jobs` (accepts 202) and returns the job
  id and the `Retry-After`; `refineJob(id:config:)` does `GET /v1/refine/jobs/{id}` and returns
  `RefineJobStatus` (`.queued(position:)`, `.running`, `.done(RefineJobResult)`, `.failed(reason:)` plus
  the `Retry-After`). `cancelRefineJob(id:config:)` does `DELETE /v1/refine/jobs/{id}` (204). All three
  are one request with no retry; `NemotronRefiner` owns the waiting. A 404 is
  `.http(status: 404)`. The upload uses a second session with a 15-minute resource timeout, because a
  20-minute window is up to 38 MB and the live session gives a request 120 s.
- `createRecapJob(transcript:title:project:language:config:)` does `POST /v1/recap/jobs` with a JSON
  body (accepts 202); `recapJob(id:config:)` and `cancelRecapJob(id:config:)` are the `GET` and the
  `DELETE`, as for refine jobs. `RecapJobState` is `.queued(position:)`, `.running`,
  `.done(RecapJobResult)` (Markdown and `truncated`) or `.failed(reason:)`; `done` without a recap is
  `.badResponse`. `MeetingRecapper` owns the waiting. The app never sends a prompt: the gateway writes it.
- `GatewayError` maps the wire: 401 `.unauthorized`, 413 `.tooLarge(reason:)`, 415 `.unsupportedAudio`,
  429 `.rateLimited(retryAfter:)`, 502/503 `.upstream(status:retryAfter:)`, any other status `.http`,
  no HTTP answer `.transport`, an undecodable 200 `.badResponse`, and `.notConfigured`. Each has a short
  `userMessage` for the HUD and the Settings status row.
- Retryable errors are `.rateLimited`, `.upstream` and `.transport`. Transport errors count on purpose:
  a laptop changing Wi-Fi mid-meeting should not cost a chunk. Everything else is thrown at once.
- `GatewayRetryPolicy`: `live` is 5 attempts with waits of 1, 2, 4 and 8 s (exponential from 1 s, capped
  at 30 s). A `Retry-After` header replaces the computed wait and is capped at 60 s, so a bad header
  cannot park a chunk for an hour. `single` is one try with no waiting.

`GatewayCircuit.swift` decides how hard to try each chunk. Chunks are transcribed one after another, so
during an outage a full backoff per chunk would build a backlog that outlives the meeting.

- Healthy: `.send` with the live policy.
- After a chunk fails with a rate-limit, upstream or transport error, the circuit opens for a 30 s
  cool-down. During the cool-down the decision is `.skip`: the chunk is marked failed without a request.
- After the cool-down the next chunk is a `.probe`: one try with the `single` policy. Success closes the
  circuit.
- A 401 (or a missing configuration) sets `unauthorized`. Every chunk is then skipped until `reset()`,
  which happens when the user changes the URL or key or a Test connection passes.
- 413, 415, other statuses and bad responses are about one chunk, not about the gateway's health, and do
  not open the circuit.

## Failure and retry flow

`MeetingTranscriber.swift` turns closed chunks into transcript lines. `MeetingSession` calls it for one
chunk at a time, in order (a serial task chain, `sttChain`). The rule is that a chunk is never dropped
silently.

1. `transcribe(chunk:channel:)` asks the circuit. On `.skip` the chunk is marked failed at once.
   Otherwise it is sent (live policy, or `single` on a probe).
2. On success the sentences are committed (see "From sentences to transcript lines").
3. A chunk that still fails is appended to `failed` as a `FailedChunk` (start sample, length, channel)
   and written into the transcript as a marker line:
   `[hh:mm:ss] … transcription failed (You, 12 s) …` (the label is `You` or `Them`).
4. On the first 401, `onUnauthorized` fires once: Settings shows the failed status
   (`GatewaySettings.markUnauthorized`) and the meeting HUD shows "check API key". While the
   circuit is open for an outage the HUD shows "gateway offline".
5. At finalize, `retryFailed` gives each failed chunk one more go. The audio is re-read from the meeting
   WAV with `MeetingAudioWriter.readChannel` (channel 0 = mic, 1 = system); the chunk's `startSample` is
   a frame index in that file because both count on the meeting clock. The finalize policy is 3 attempts
   with `Retry-After` capped at 20 s. A recovered chunk's marker is removed and its lines sort into place
   when the file is rewritten.
6. Before the retry an outage cool-down is cleared (it says nothing about now), but a 401 still stands.
   The retry loop stops at the first sign that the gateway is still down or still rejects the key.
7. If parts are still untranscribed at the end, their markers stay in the transcript and the audio is
   kept even when "Keep audio" is off, because it is then the only copy of what was said there. The HUD
   says how many parts were not transcribed.

Only disk errors are thrown out of `MeetingTranscriber`; gateway errors always end up as markers.

## Meeting pipeline

`MeetingSession` (`@MainActor @Observable`) owns a `MicRecorder`, a `SystemAudioTap`, two
`SpeechChunker`s, an `EchoGate`, a `MeetingAudioTimeline`, a `CaptureWatchdog`, the `DiarizationWorker`,
a `MeetingTranscriber`, a `MeetingTranscriptWriter` and a `MeetingAudioWriter`.

State machine: `idle → recording(started:) → finalizing → idle`. `isActive` also covers start-up, so the
menu cannot start a second session.

Start:

- "Start Meeting Recording" first shows `MeetingStartPrompt` for an optional context line ("Interview
  with Alex"). The context becomes the transcript's title, already in the stub file, so a crashed
  meeting's file is titled usefully too. Without context the title is `Meeting yyyy-MM-dd HH:mm`.
- The prompt's second field is an optional **project** with inline completion from the shared list
  (Tab between fields, ↓/↑ step through matches, Return starts from either). A new name is cached
  at once and POSTed in the background; the start never waits for the network. The transcript
  header gets `- Project: <name>`. The prompt has no unit test: check it on screen after changes.
- Start refuses without a configured gateway.
- The speaker model never blocks a recording. If it is loaded, the worker is reset and used. If not,
  this meeting is labelled You/Them. A model that finishes loading mid-meeting is not fed from the
  middle (its spans would sit on the wrong clock), so the decision made at start holds for the meeting.
- Mic and system tap start independently. Recording is refused only when both fail. One failing gives a
  HUD notice and a mic-only or system-only meeting.

Each tick (about every 250 ms):

1. Drain system audio first, then handle a pending tap rebuild (see "System audio capture").
2. Drain the mic and run the watchdog.
3. Align both blocks on one sample timeline (`MeetingAudioTimeline`).
4. Echo-gate the mic against the system channel (`EchoGate`).
5. Append to the WAV: gated mic on channel L, system audio on channel R. Flush every 4 ticks.
6. Feed one `SpeechChunker` per channel.
7. Feed pending system audio to the diarizer every 5 s, and always before a closed system chunk is
   dispatched, so sentence labels cannot race ahead of their speaker spans.
8. Dispatch closed chunks to the transcriber chain and refresh the HUD.

Stop: cancel the tick task, drain and close the system tap, stop the mic (see below), call
`timeline.align` and then `timeline.flush()`, gate and write the tail, flush both chunkers, feed the
diarizer, wait for the transcriber chain, retry failed chunks, collapse speaker labels if needed, read
the WAV's two channels if the meeting will be refined, finalize the markdown atomically, then encode or
remove the audio. The state returns to idle, and the Nemotron refinement runs after that, in the
background (see "Nemotron refinement").

Both channels are 16 kHz mono Float32 before any meeting logic. The mic channel is always `You`. The
system channel is the remote participants and is the only one that is diarized.

### Microphone capture (`MicRecorder`)

- It uses `AVCaptureSession` + `AVCaptureDeviceInput`, not `AVAudioEngine`. The engine does not reliably
  honour a forced input device on macOS: setting `kAudioOutputUnitProperty_CurrentDevice` succeeds, HAL
  `ResumeIO` returns 0, but no buffers flow for Bluetooth devices such as AirPods. Do not switch back.
- The device is resolved from the pinned UID (`AVCaptureDevice(uniqueID:)`), falling back to
  `AVCaptureDevice.default(for: .audio)` when nothing is pinned or the pinned device is not connected.
- `output.audioSettings` pins linear PCM Float32 mono but deliberately no sample rate. The sample-rate
  key is silently ignored on macOS in many configurations, so the code would hold native-rate samples
  while treating them as 16 kHz. Pinning the format keys does matter: without it CMIO was seen to
  negotiate Int16, fail to rebuild its converter, and then deliver metadata-valid but all-zero audio.
- The real input format is read from each `CMSampleBuffer`. An `AVAudioConverter` to 16 kHz mono Float32
  is built lazily and rebuilt if the rate or channel count changes mid-session.
- The converter's input block must signal `.noDataNow`, not `.endOfStream`, once its buffer is handed
  over. Flushing the resampler on every callback breaks continuity at buffer boundaries and produces
  audio that cannot be transcribed.
- `stop()` tears the session down explicitly (removes outputs and inputs inside a configuration block,
  clears the sample-buffer delegate) before dropping it. Otherwise macOS keeps the orange microphone
  indicator on, because the session keeps its device input past `stopRunning`.
- `stop()` logs capture counters and flags a "silent capture" (many buffers, peak near zero), which is
  the broken-CMIO-converter state.
- The meeting loop uses `drainSamples()` so a long recording does not grow the buffer without bound.
- **Session start and stop never run on the main actor** (ora 0a6cd7f). `start`, `restart` and `stop`
  are `async` and run on a private serial `controlQueue`; `stopInBackground()` is the fire-and-forget
  form for synchronous callers. `AVCaptureSession.startRunning()` blocks, and in ora a rebuild right
  after a Bluetooth headset's input vanished once stalled for over five minutes, which on the main actor
  froze the menu, the HUD and Stop. The serial queue also orders a stop after any queued start.
  `MeetingSession`'s watchdog rebuild calls the atomic `restart` in a background task;
  `micRebuildInFlight` pauses the watchdog meanwhile. `stop()` closes the system tap before it waits on
  the mic, and does not wait for a rebuild that is still in flight. `SystemAudioTap.start`/`stop` still
  run on the main actor. This was not verified against a real Bluetooth disconnect, in ora or here.

`AudioDevices.swift` is a CoreAudio HAL wrapper for the device picker. `AudioDevicesObserver` listens to
`kAudioHardwarePropertyDevices` and `kAudioHardwarePropertyDefaultInputDevice`, so the picker updates
when devices come and go. The UID stored under `inputDeviceUID` is the HAL device UID and is passed
straight to `AVCaptureDevice(uniqueID:)`.

### System audio capture (`SystemAudioTap`)

- It uses a CoreAudio process tap (`CATapDescription(monoGlobalTapButExcludeProcesses: [])`,
  `AudioHardwareCreateProcessTap`) and a private aggregate device named `muesli-audio-tap`. It is
  deliberately not ScreenCaptureKit.
- The IOProc converts the tap's real format to 16 kHz mono with `AVAudioConverter`, under the same
  `.noDataNow` rule as `MicRecorder`.
- The private aggregate can still appear in HAL input enumeration inside the owning process.
  `AudioDevices.listInputs()` must keep filtering out the exact `SystemAudioTap.aggregateName`, or a user
  could pin muesli's own tap as their microphone.
- The tap format follows the default output device. A HAL listener on the default output device sets a
  restart flag; `MeetingSession` drains, tears down and rebuilds the tap.
- The rebuild is debounced by 1 s and retried up to 5 times before the meeting degrades to mic-only
  (HUD notice, and a `· mic only` suffix on the meeting HUD). An immediate rebuild races the device
  transition and fails with `'!dev'`, especially on Bluetooth.
- `SystemAudioTap.start()` clears the restart flag. The listener lives for the app's lifetime; a stale
  flag from a device switch between meetings once tore down a healthy tap on the next meeting's first
  tick and cost that meeting its system audio.
- The tick drains the tap before rebuilding it, because `start()` clears the tap's buffer.

### Mic watchdog (`CaptureWatchdog`)

`AVCaptureSession` is bound to one device at start and never migrates. Unplugging headphones mid-meeting
starves the mic channel silently while system audio carries on. A healthy device delivers buffers even
in silence, so 8 ticks (about 2 s) with zero delivered samples means the device is gone. The watchdog
then returns `.restart` and `MeetingSession` rebuilds the mic session in the background (pinned device,
or the current default). After 5 restarts without samples it returns `.giveUp` and the meeting continues
system-audio-only with a HUD notice.

### Shared timeline (`MeetingAudioTimeline`)

The two sources deliver with independent buffer phase. Each channel has a carry queue and only
`min(mic, system)` frames are emitted per tick, so cross-channel jitter is absorbed without loss.

- Do not pad per tick to `max`. That inserts micro-silence into a live channel and inflates the clock.
- Silence is injected only when the emitted clock is more than a stall threshold (1 s) behind the wall
  clock, and then as one contiguous block, so a dead channel becomes silence instead of shortening the
  other channel.
- `stop()` must call `timeline.flush()` to emit the queued surplus, zero-padded to equal length.

The emitted sample count is the meeting clock. Chunk offsets, diarization spans, transcript timestamps
and WAV frame indices all count on it, which is what makes the retry from the WAV possible.

### Echo gate (`EchoGate`)

A cheap stand-in for echo cancellation, for people on laptop speakers: without it the remote voices leak
into the mic and are transcribed twice, once as `You`. It runs before both mic chunking and WAV writing.

- It keeps up to 500 ms of speaker lag (`maxLagSamples = 8_000`) and searches in 5 ms steps.
- The mic is gated in 120 ms sub-blocks (`subBlockSamples = 1_920`). A sub-block is zeroed when its
  best-lag absolute normalized correlation against the speaker channel reaches `0.55`, provided the
  sub-block's RMS is at least `0.0025` and the speaker signal's at least `0.01`.
- Sub-block granularity is the double-talk protection: the user's own speech dominates most sub-blocks,
  while echo-only pauses still trip the gate.
- Do not add a residual-ratio threshold computed from the same projection. `sqrt(1 − corr²)` is just a
  higher correlation threshold in disguise, and it once silently disabled the gate; real room-filtered
  echo rarely correlates that strongly (see the test `multipathEchoWithoutLocalSpeechIsZeroed`).

### Chunking (`SpeechChunker`)

Energy-gated, deliberately not a VAD model. It analyzes 100 ms frames (1,600 samples). A frame is speech
when its RMS is at least `max(0.004, 3 × rolling noise floor)`. 0.7 s of quiet closes a chunk once it is
at least 3 s long. At 30 s the chunk is force-cut at the quietest frame in the trailing 5 s. A 0.5 s
pre-roll preserves onsets. Silence-only audio is bounded to the pre-roll and is never sent. Chunks are
therefore 3 to 30 s (a final flushed chunk can be shorter), far inside the gateway's limits.
`SpeechChunk.startSample` is the chunk's offset on the meeting clock.

### Diarization (`DiarizationWorker`, `SpeakerMapper`)

- `DiarizationWorker` is an actor and the sole owner and caller of the streaming Sortformer model
  `mlx-community/diar_streaming_sortformer_4spk-v2.1-fp16` (236 MB, up to four remote speakers) and its
  arrival-ordered streaming state. It is loaded at launch; concurrent `load()` calls share one task.
- It is best-effort. A load failure or a feed failure never stops a meeting. A feed failure degrades the
  rest of that session to `Them`, because the streaming state cannot skip a block and stay on the clock.
- **Global-clock invariant.** Spans returned by `feed()` must be on seconds-from-meeting-start, the same
  clock as the transcript sentences. The worker passes the package's span times through unchanged and
  feeds contiguous audio from the start of the meeting. Never reset timestamps per feed. If a
  multi-speaker recording maps everyone to the wrong speaker after a package update, check whether the
  package now returns chunk-relative spans, and if so add the fed-sample offset exactly once in
  `DiarizationWorker`.
- `SpeakerMapper.attribute` splits a sentence at diarization boundaries using synthetic word timestamps
  (even interpolation across the sentence, since only sentence-level times are available). Runs shorter
  than 3 words adopt a neighbour's speaker so span noise cannot produce one-word label flicker. A
  sentence with no overlapping span inherits the previous remote speaker.

### From sentences to transcript lines (`MeetingTranscriber.commit`)

- Sentence times are shifted by the chunk's start on the meeting clock.
- Vocabulary rules are applied (`TranscriptPostProcessor.applyingVocabulary`): literal, case-insensitive,
  word-boundary-anchored where the phrase's edges are word characters, in list order, one pass per rule.
- `TranscriptPostProcessor.isLikelyHallucination` then drops noise. The transcription model is
  multilingual and turns coughs and laughs into short foreign fragments, so fragments of 3 words or
  fewer that are mostly non-Latin script are dropped, as are lone words under 0.4 s that are not known
  backchannels ("yeah", "okay"…). Full sentences in another script are kept.
- Mic sentences are labelled `You`. System sentences are labelled `Speaker N` through `SpeakerMapper`
  when diarization is active, else `Them`.
- If the whole meeting saw at most one remote speaker, `Speaker N` labels collapse to `Them` at finalize.

### Transcript file (`MeetingTranscriptWriter`)

- Every meeting has its own folder (ora f126b29): `<meetings folder>/yyyy-MM-dd HH.mm <title>/` with
  `transcript.md`, `transcript.wav` while recording, `transcript.m4a` after, and
  `screenshots/hh.mm.ss-N.png`. `<title>` is the context line from the start prompt, or `Meeting`, made
  safe for a folder name by `sanitizedTitle` (`/ \ : | ? * " < >` and control characters become `-`,
  120 characters at most; the title inside the file keeps what the user typed). A name collision gets
  ` (2)`, ` (3)` on the folder. `folderURL` is the meeting folder, `fileURL` the transcript.
- muesli has no generated title, so the folder is not renamed after finalize (ora's `renameFolder` was
  not ported). Loose files from versions before the folders are left where they are.
- A stub (title, `- Started:` line, `## Transcript`) is written at start. Every committed segment is
  synced to disk as `[hh:mm:ss] Label: text`. Consecutive segments with the same label within a 3 s gap
  are merged by rewriting only the open tail paragraph. A crash leaves valid markdown through the last
  commit.
- Segments have a `kind`: `.speech`, `.failed` or `.screenshot`. A failure marker or screenshot line is
  written at once and never merges into a paragraph. Removing a marker changes only the in-memory list; finalize rewrites the file.
- **What a person typed into a transcript is never thrown away.** The writer remembers what a file
  looked like after its own last write (`FileStamp`: inode, size, modification time) and looks again
  before the next one, the last time right before a temp file replaces it (`write(_:to:expecting:)`,
  a POSIX `rename`). The stamp is always of the file the app wrote: `fstat` on its open handle for the
  live file, the temp file before the rename for a replacement, the new descriptor for a side file.
  It is never read back from the path, where an editor's replacement could be taken for the app's own
  version. A file that changed is the user's from then on and gets nothing more from the recording.
- `transcript.md` itself and the side files (`transcript (recorded).md`, `transcript (refined).md`) are
  created with `O_EXCL` (`createExclusive`) and written through the descriptor that created them; the
  app never opens a transcript by name. A name that is taken gets a number
  (`transcript (refined 2).md`). A side file is replaced later only if the app made it in this run and
  it is still as the app left it, and one whose first write fails is removed only while its name
  still stands for the file the app made. Side files get the permissions of `transcript.md`.
- A replacement keeps the destination's permissions, extended attributes (Finder tags) and access
  list: they are put on the temp file before the rename.
- Limit that remains: a save landing between the last look and the rename, or an in-place save while
  the app writes through its handle, is lost. Closing it needs the editor's cooperation.
- Editing `transcript.md` while the meeting is recorded (a save by replacement or in place) moves the
  recording to `transcript (recorded).md` next to it (`transcript (recorded 2).md` if that one is edited
  too): it starts with everything so far and is appended to like the original, so a crash still leaves
  the whole transcript. `savedURL` is the file the app writes to; finalize writes there and the HUD
  says so. A `transcript.md` that was moved away is made again.
- Finalize sorts the segments by start time and atomically replaces the file (temp file + replace) with
  title, start time, `- Duration:`, `- Model:` and the transcript. The model line is the model name the
  gateway reported plus ` (gateway)`, and ` · sortformer-4spk-v2.1` when diarization was active.
- `rewriteFinal` writes the file again after finalize; the refinement uses it, passing its segments
  (`rewriteFinal(duration:modelLine:segments:)`), which the writer keeps only if the write succeeds:
  after a failed write the segments, and so the recap's source, are the saved ones. `finalize`
  remembers the file's stamp. If it changed (the user edited the saved transcript while the refinement
  ran), the file is left alone and the new version goes to `transcript (refined).md` next to it.
- `setRecap` puts a `## Recap` section between the header list and `## Transcript` (see "Recap"). It
  edits each file as it is on disk and replaces it atomically; a file saved by someone else between
  the read and the replacement is read and merged again (`recapAttempts`, 3) and then left alone.
  `insertingRecap` is a pure function and must never delete the user's text. The writer remembers the
  recap it wrote into each file (`recapWritten`), and only a `## Recap` section before `## Transcript`
  that still begins with exactly those lines is replaced (just those lines). Any other `## Recap`
  section there is the user's (handwritten, or the app's after an edit): `insertingRecap` returns nil
  and that file gets no recap. A second heading such as `## Recap (muesli)` was considered and not
  done: it would need the same ownership rule again and leaves two recaps to reconcile. A `## Recap`
  heading after `## Transcript` is the user's notes and is not in the way; in a file without
  `## Transcript` the recap goes after the header list, nothing is removed, and a `## Recap` anywhere
  counts as the user's. Applying it twice with the same recap changes nothing.
  The writer remembers the recap, so a later `rewriteFinal` keeps it, and the recap's own write does
  not count as an edit by the user.
- `setRecap` returns a `RecapWrite`: per file `written`, `occupied`, `conflicted`, `missing` or
  `failed` (a write error, or a file that is there but cannot be read or looked at; only `ENOENT`
  is `missing`). One file failing does not
  stop the others; `summary` is the log line and `hudMessage` the HUD's.
- A new kind of timestamped entry is one more `Segment.Kind` case plus one more branch in `renderEntry`.
  The screenshot entry was added that way (next section).

### Screenshots (`ScreenCapturer`, `HotKeyManager`, `ScreenshotShortcut`)

- One global hotkey, default ⇧⌘7 (⇧⌘3/4/5/6 belong to macOS), changeable in Settings. It is registered
  with Carbon `RegisterEventHotKey` (`HotKeyManager`), which needs no Accessibility permission. A
  registration failure (combination taken) is shown in Settings (`AppModel.hotKeyError`). A hotkey needs
  ⌘, ⌥ or ⌃. Carbon key repeat is de-duplicated until release. `AppModel.startHotKey()` is called from
  `applicationDidFinishLaunching` after the XCTest guard, so tests never register a hotkey.
- `MeetingSession.takeScreenshot()` (hotkey and menu item): outside a recording meeting it only shows the
  HUD hint "start a meeting to add screenshots". Otherwise `ScreenshotTaker.take` checks the Screen
  Recording permission (`CGPreflightScreenCaptureAccess`; if missing, `CGRequestScreenCaptureAccess` and a
  HUD line saying how to grant it), captures through the `ScreenCapturing` protocol, writes the PNG and
  adds the entry. It awaits off the drive tick, so audio capture is never blocked. A meeting finalized
  during the capture drops the screenshot (the transcript file is closed by then).
- `SystemScreenCapturer` captures the display under the mouse pointer with
  `SCScreenshotManager.captureImage`, at pixel size, no cursor, excluding muesli's own app (the HUD).
- Files: `screenshots/hh.mm.ss-N.png` in the meeting folder (ora's layout), named by the meeting-clock
  time of the press (`timeline.sampleCount / 16000`) and the screenshot's number in the meeting, so two
  in the same second cannot collide. The folder is created with the first screenshot and is never
  deleted by muesli.
- Transcript line, as in ora: `[hh:mm:ss] Screenshot: ![Screenshot](<screenshots/hh.mm.ss-N.png>)`.
  Written to the incremental file at once and re-rendered, time-sorted, at finalize. The refinement
  keeps screenshot entries.
- The hotkey, the capture and the HUD behaviour are muesli's own (ora uses a bare `/` key through an
  event monitor, and includes its own windows).
- The HUD notice ("screenshot added") pauses the drive tick's HUD refresh for 2 s (`noticeUntil`).

### Audio file (`MeetingAudioWriter`)

- During the meeting it maintains a stereo 16-bit 16 kHz WAV next to the transcript (`transcript.wav`).
  `flush()` patches the RIFF header and fsyncs about once a second, so a crash leaves a playable file.
- `readChannel(_:startFrame:frameCount:)` reads one channel back as floats for the finalize retry. It
  flushes first and returns a short read when asked past the end.
- Normal finalize with audio kept: encode 64 kbps stereo AAC to `transcript.m4a` off the main actor,
  then delete the WAV. If the encode fails the WAV is kept.
- With "Keep audio" off and nothing left untranscribed, the WAV is removed and no audio remains.
- A disk write error mid-meeting stops capture and closes both files as they are: the incremental
  transcript and the WAV are left on disk, and the transcript is not rewritten.

### Nemotron refinement (`TranscriptRefinement`, `NemotronRefiner`)

Parakeet is the live engine only. With **Refine transcript with Nemotron after the meeting** on
(`meetingRefineWithNemotron`, default on), the recording is transcribed again with NVIDIA Nemotron 3.5
Transcribe and that transcript replaces the live one. It is ora's refinement (941a6a2) with the model
moved to the transcription server: the app has no Nemotron code, no MLX LM and never downloads the model.

- **Order.** `finalize` reads both channels of the WAV into memory (`TranscriptRefinement.readMeetingWAV`),
  then saves the Parakeet transcript and the audio as usual, and only then schedules the refinement
  (`scheduleRefine`). The meeting is on disk and usable before any refine request is sent. The state is
  idle while it runs, so the next meeting can start; refinements of several meetings run one after
  another (`refineChain`).
- **When it is skipped.** The setting is off, there is no WAV, the gateway is not configured, the key was
  rejected during the meeting, or the transcript has no speech and no failure marker.
- **Client** (`NemotronRefiner`, the contract's client rules): the L+R mixdown is cut into 20-minute
  windows (`windowSeconds`), sent one at a time. Each window: `POST /v1/refine/jobs` (429, 503 and
  transport errors are retried, 5 tries, `Retry-After` honoured up to 120 s), then `GET` polls, waiting
  the answer's `Retry-After` (5 s without one, clamped to 1…60 s). Transient poll errors are retried
  until the deadline. A window of pure digital silence is not sent. `now` and `sleep` are injected
  for the tests.
- **Timeouts** (`NemotronRefiner.Timing`). The contract's limit: a window that has not finished 30
  minutes after the first poll that reported `running` is `RefineError.timedOut`; time in the queue is
  not counted. Two safety limits of the app's own, so one stuck job cannot hold every later refinement:
  3 hours still queued after the upload, and 30 minutes without any answer from the gateway.
- **Giving up cancels the job.** Whenever the app stops waiting for an uploaded job (timeout,
  cancellation, a `failed` job, an answer it cannot use), it sends `DELETE /v1/refine/jobs/{id}`
  (`GatewayClient.cancelRefineJob`, one 5 s try, errors ignored), so the job frees the key's slot at
  once. Not after a 404 (the job is gone) and not after a fetched `done`. The request runs in a detached
  task because a cancelled task cannot make one.
- **Any failure keeps Parakeet**: a 404 (a restart lost the job), a `failed` job, a timeout, 401, 413,
  a body that is not the contract, zero words, or a text that still looks looped
  (`TranscriptRefinement.isLooped`). Partial results are never mixed with Parakeet. The saved transcript
  is simply not touched.
- **Loops** are the server's job (it re-runs a looping window in 5-minute pieces and reports what it
  left out in `skipped`, which the app logs).
- **Labels** (`TranscriptRefinement.label`, ported as is). Nemotron's speaker ids are local to a window
  (`localSpeaker` is `"<window start s>/<id>"`), so each local speaker is labelled as a whole: `You`
  when most of its words are louder on the gated mic channel, otherwise the live Sortformer speaker
  with the most overlap (spans taken at finalize, on the meeting clock), which keeps `Speaker N`
  consistent across windows. Runs under 3 words adopt a neighbour; one remote speaker or none collapses
  to `Them`.
- **Result.** Speech segments and failure markers are replaced by the refined segments (vocabulary
  rules applied); screenshot entries stay. The file is rewritten with `rewriteFinal`, and the model line
  becomes the job's `model` (`nemotron-3.5-transcribe-30b-a4b-nvfp4`) plus ` · sortformer-4spk-v2.1`
  when diarization was active, as in ora.
- **HUD.** `meeting saved → <folder> · refining…`, then `refining transcript n/m` with
  `· uploading…`, `· queued (k)…` or `…`, then `transcript refined ✓` or `<saved message> · not
  refined`. Progress has a minimize button. Refinement lines are not shown while another meeting is
  starting, recording or finalizing.
- **Quit** gives refinements up: `applicationShouldTerminate` calls `MeetingSession.abandonRefinements()`,
  which cancels the running one, waits for its `DELETE` (a few seconds at most) and drops the queued
  ones. The Parakeet transcripts are already saved and stay. A force quit or a crash cannot cancel; the
  job then expires on the gateway by itself.
- Memory: both channels are held as floats until the meeting's refinement ends (about 460 MB per hour
  of meeting), as in ora.

### Recap (`MeetingRecapper`)

With **Add a recap at the top of the transcript** on (`meetingRecap`, default on), a finished
transcript gets a `## Recap` section above `## Transcript`: a short summary, then `### Topics`,
`### Decisions`, `### Open questions` and `### Action items` (by owner, as checkboxes), each only when
there is something in it. A language model behind the gateway writes it (contract v1.3); the app has
no model and no prompt. There are no talk-time statistics, on purpose.

- **When.** Once the transcript is settled: at the end of the meeting's refinement, whether it
  succeeded or not (`scheduleRefine`), or right after finalize when there is no refinement
  (`scheduleRecap`). Recaps have a chain of their own (`recapChain`), so a recap that waits for the
  model does not hold the next meeting's refinement back.
- **What is sent.** `MeetingTranscriptWriter.recapSource()`: the speech paragraphs as in the file,
  without screenshots and failure markers, plus the title and the project. Under
  `MeetingRecapper.minimumWords` (30) words nothing is sent.
- **Client** (`MeetingRecapper.recap`): `POST /v1/recap/jobs` (429, 503 and transport errors retried,
  5 tries), then polls like the refiner. Limits (`Timing`): 35 minutes running, 3 hours queued, 30
  minutes without an answer. Giving up cancels the job (`DELETE`), except after a 404. A running
  recap that is cancelled keeps one of the key's 2 places until the model has answered (the gateway's
  rule), and a quit in the middle of the `POST` can leave a job nobody fetches (it holds a place for
  up to an hour). Either way one place is left, and a full key is a 429 that the submit retries. A `truncated`
  result (the transcript was longer than the model reads) gets `truncatedNote` under it.
- **Into the file.** `MeetingTranscriptWriter.addRecap(using:config:)` asks and then calls `setRecap`,
  which writes `transcript.md`, the recorded copy if the recording ended in one, and, when the
  refinement saved one, `transcript (refined).md`. What the user changed in the file stays, a file
  with a recap of the user's gets none, and a transcript that was moved away is not made again.
- **No recap made leaves the transcript as it is**: one log line (category `Meeting`), nothing on
  screen. A gateway without a recap service answers 404, which is such a failure. When a recap was
  made, the log line says which file got it and which did not (an error line if a write failed);
  the HUD shows `recap added ✓`, or `partial recap: 1 of 2 files` when another file that is there
  did not get it (the difference first: the HUD cuts a long line at its end).
- **Quit and updates.** `isRecapping` holds an update back like `isRefining` (`UpdateBlocker.recapping`),
  and `abandonRefinements()` gives recaps up too. A recap is not picked up again after a relaunch.

### HUD and start prompt

- `HUD` is a floating top-right `NSPanel` (`.hudWindow` material, nonactivating). During a meeting it
  shows `● meeting mm:ss`, a three-bar level meter driven by the larger of the mic and system peaks, and
  the last committed transcript line. Flat bars mean no audio is flowing. One-line gateway states
  ("check API key", "gateway offline") replace the status text.
- The panel is draggable from anywhere (`isMovableByWindowBackground` plus `mouseDownCanMoveWindow`
  overrides on the container and effect views; plain layer-backed views refuse the drag).
- `HUD.show` detects a user drag by comparing the panel's frame with the origin it last set. Polling is
  enough because the meeting tick calls `show` every 250 ms. From then on it anchors the panel's top-left
  at the dragged spot, so height changes grow downward. The spot is dropped if a display change leaves it
  offscreen.
- The minimize button appears only when `show` gets an `onMinimize` closure. Clicking it hides the panel
  and sets `MeetingSession.hudMinimized`; the tick stops re-showing the HUD while recording continues.
  "Show Meeting HUD" in the menu clears the flag. The button subclasses `NSButton` to accept the first
  mouse, because the panel never becomes key and muesli is a background app.
- `MeetingStartPrompt` is a borderless nonactivating panel that overrides `canBecomeKey`, so its text
  field takes typing without activating the app. Return starts the meeting, Esc cancels, and losing key
  status (a click elsewhere) also cancels, so a stray click never starts a recording.

## Permissions

muesli needs three grants and no others. There is no Accessibility permission.

- **Microphone**: requested through `AVCaptureDevice.requestAccess` at the first meeting start.
- **System Audio Recording**: needed for the CoreAudio process tap, with `NSAudioCaptureUsageDescription`
  in the Info.plist. There is no request API; the OS prompts when the tap is first created. macOS lists
  the grant under System Settings → Privacy & Security → Screen & System Audio Recording, which is the
  pane the "System Audio Privacy…" menu item opens.

- **Screen Recording**, only for the screenshot hotkey. No Info.plist usage string exists for it. The
  first press calls `CGRequestScreenCaptureAccess` (system dialog); until it is granted, presses show a
  HUD line and capture nothing. After granting, macOS may need muesli restarted before capture works.
  It is the same Settings pane as System Audio Recording.

A denial or a tap failure is not fatal when the mic works, and the reverse. Keep these fallbacks when
changing capture setup.

## Swift concurrency

- The targets set `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` and `SWIFT_APPROACHABLE_CONCURRENCY = YES`.
  Every type is MainActor-isolated unless marked otherwise.
- Anything that runs on an audio or GCD thread (capture delegate callbacks, the tap's IOProc, HAL
  listeners) must be `nonisolated`, and `@unchecked Sendable` with its own lock or queue. `MicRecorder`
  and `SystemAudioTap` are the patterns to copy.
- Pure value types and helpers used off the main actor are marked `nonisolated` (`SpeechChunker`,
  `EchoGate`, `MeetingAudioTimeline`, `CaptureWatchdog`, `SpeakerMapper`, both writers, the gateway
  types). Do not remove those annotations casually.
- A delegate conformance that must not inherit the type's isolation uses the
  `extension X: nonisolated Protocol` form (see the capture delegate in `MicRecorder.swift`).
- `DiarizationWorker` is an actor so model calls are serialized. Actors are reentrant across `await`,
  which is why `load()` shares one in-flight task instead of checking for nil.
- `MeetingAudioWriter.finishAndEncodeM4A` runs in a detached task with a `nonisolated(unsafe)` capture.
  That is safe only because the writer has a single owner and nothing touches it after the tick stops.
- `SWIFT_UPCOMING_FEATURE_MEMBER_IMPORT_VISIBILITY` is on: import every module whose members you use.

## Deliberately not in the app

Do not reintroduce these unless the maintainers ask for it:

- Push-to-talk dictation, the local LLM and everything around it (MLX LM, presets, system prompts, model
  downloads), and the LLM-generated title. (ora's local recap is not there either; muesli's recap is
  made behind the gateway, see "Recap".)
- Local speech-to-text. Parakeet and Nemotron are not downloaded or run on the Mac.
- Text injection into other apps and the Accessibility permission. The one global hotkey is the
  screenshot hotkey (Carbon, no Accessibility).
- MIDI, export to a notes app, remote volume control, the message bubble.
- The dongle hardware folder, `tools/`, `.github/`, and ora's non-meeting docs.
- Any shared or cloud store for transcripts or audio, and any consent notice.
- Sharing screenshots anywhere: they stay in the meeting folder on the Mac, like transcripts.
- Nemotron on the Mac (ora's `NemotronTranscribeModel`, a 20 GB download): it runs on the transcription server only.
- ora's `tools/compare-asr.py` (ora d08ece3, an offline Parakeet/Qwen comparison script).

One leftover from ora is still in the code: `HUD.swift` keeps the badge/pill drawing (`HUDBadge`), which
nothing passes any more. Several comments say "Parakeet": that is the model behind the gateway, not something on the Mac. `Package.resolved` lists `mlx-swift-lm` and `swift-transformers` because
`mlx-audio-swift` depends on them; the project itself references only `mlx-audio-swift`.

## Manual verification

Capture, permissions, device switching and transcription quality cannot be unit-tested. After changes in
those areas, test with a signed installed build and check what applies:

- First run: the two permission prompts, the speaker-model download, and a meeting started before the
  model is loaded (You/Them labels).
- A mixed mic + system recording: timestamps, title from the context line, the meeting folder
  (`yyyy-MM-dd HH.mm <title>/` with `transcript.md` and `transcript.m4a`), a title with `/` or `:` in it.
- A few minutes of a two-speaker remote source (Speaker 1 / Speaker 2).
- Laptop speakers: leaked remote audio must not appear as `You`; real double-talk must survive.
- Denied System Audio Recording (mic-only fallback); system-only capture.
- Switching the default output device, and unplugging the microphone, during a meeting.
- Updating: an older installed release finds the new one (**Check for Updates…**, and by itself within
  6 hours), installs it and relaunches; the macOS permissions are still granted afterwards; no update
  window during a meeting; "Install and Relaunch" pressed during a meeting saves the meeting first;
  Start pressed right after "Restart to Update" shows "updating muesli…" and records nothing; a quit
  request sent while a meeting records after an approved relaunch (`osascript -e 'quit app "muesli"'`
  stands in for a late installer) leaves the meeting running and muesli quits after it.
- Gateway failures: a wrong key (401 halt, then fixing it in Settings), the gateway unreachable for a
  while (markers, then recovery at finalize), unreachable until the end (markers stay, audio kept).
- `kill -9` during a meeting: the markdown and the WAV must be usable.
- A custom folder, and "Keep audio" off.
- Nemotron refinement against the real gateway: a short meeting (HUD progress, model line, labels
  `You`/`Them`/`Speaker N`, screenshots still in place), a meeting over 20 minutes (two windows), the
  gateway or the transcription server down after the meeting (Parakeet transcript untouched, "not refined"), a second
  meeting started while the first is being refined, editing the saved transcript during a refinement
  (`transcript (refined).md`), editing `transcript.md` during the recording (`transcript (recorded).md`,
  the edit untouched), quitting during a refinement (the gateway log shows the DELETE, and the
  next meeting's upload is not rate limited), and the setting off.
- Recap against the real gateway: a meeting with a refinement (the recap appears above `## Transcript`
  some minutes after "transcript refined", in the meeting's language), one with the refinement off,
  the recap service down (transcript untouched, one log line), a transcript edited before the recap
  arrives (the edit stays), a `## Recap` written by hand before it arrives (no recap added), quitting while a recap is pending (the gateway log shows the DELETE), and
  the setting off.
- Unplugging or switching off a Bluetooth headset mid-meeting: the menu, the HUD and Stop must stay
  responsive while the mic is rebuilt.
- Screenshot hotkey: in a meeting (PNG in the meeting's `screenshots` folder, line in the transcript at the right time,
  HUD not in the picture, multi-display: the display under the mouse), outside a meeting (hint only),
  Screen Recording not granted (system prompt, HUD guidance, audio unaffected), a taken combination
  (message in Settings), and a rebind in Settings.

Diagnose with `log stream --predicate 'subsystem == "studio.oio.muesli"'` (categories `App`, `Meeting`,
`Transcriber`, `Nemotron`, `Mic`, `SystemTap`, `Diarization`, `LoginItem`, `Update`). All remote speech on one wrong speaker
points first to the global-clock invariant. `You` copies of played audio point to `EchoGate`. Lost system
audio after an output switch points to the tap restart.

## File map

App sources, in `muesli/`:

| File | Role |
|---|---|
| `muesliApp.swift` | `@main` entry |
| `AppDelegate.swift` | status item, menu, Settings window, quit handling |
| `AppModel.swift` | the one model object; launch warm-up |
| `ContentView.swift` | Settings window |
| `GatewaySettings.swift` | gateway URL, API key in the Keychain, `SecretStore`, connection status |
| `GatewayClient.swift` | HTTP client (transcribe, health, refine jobs, recap jobs, projects), `GatewayError`, `GatewayRetryPolicy`, `WAVEncoder`, `AlignedSentence` |
| `NemotronRefiner.swift` | refine-jobs client: windows, upload, poll, timeout |
| `MeetingRecapper.swift` | recap-jobs client: send the transcript, poll, timeout; `addRecap` |
| `TranscriptRefinement.swift` | refined words to labelled segments, WAV read-back, mixdown |
| `GatewayCircuit.swift` | cool-down, probe and 401 halt |
| `MeetingSession.swift` | meeting state machine, tick loop, finalize, background refinement and recap |
| `MeetingTranscriber.swift` | chunk to transcript lines, failure markers, finalize retry |
| `MicRecorder.swift` | microphone capture |
| `SystemAudioTap.swift` | system audio capture |
| `AudioDevices.swift` | input device list and observer |
| `MeetingAudioTimeline.swift` | shared sample clock for both channels |
| `EchoGate.swift` | removes speaker leakage from the mic channel |
| `SpeechChunker.swift` | cuts 3–30 s chunks at silence |
| `CaptureWatchdog.swift` | detects a dead mic |
| `DiarizationWorker.swift` | Sortformer actor |
| `SpeakerMapper.swift` | maps speaker spans onto sentences |
| `TranscriptPostProcessor.swift` | vocabulary rules, hallucination filter |
| `MeetingTranscriptWriter.swift` | meeting folder, crash-safe markdown transcript, screenshot paths, the recap section |
| `MeetingAudioWriter.swift` | rolling WAV, channel read-back, AAC encode |
| `ScreenCapturer.swift` | `ScreenCapturing` protocol, ScreenCaptureKit capturer, `ScreenshotTaker` |
| `HotKeyManager.swift`, `ScreenshotShortcut.swift`, `ShortcutRecorder.swift` | Carbon hotkey, its value and storage, the Settings recorder |
| `HUD.swift` | floating status panel |
| `MeetingStartPrompt.swift` | context prompt before a meeting |
| `VocabStore.swift`, `VocabularyEditor.swift` | vocabulary rules and their editor |
| `LoginItem.swift` | Launch at Login |
| `AppUpdater.swift` | Sparkle updater, `UpdatePolicy` |

Elsewhere:

- `muesliTests/`: one Swift Testing file per unit above that can be tested without hardware, plus
  `GatewayStub.swift` (the fake gateway) and `SmokeTests.swift`.
- `Config/muesli-Info.plist`: base Info.plist. `muesli/muesli.entitlements`: entitlements.
- `scripts/release.sh`: ad-hoc or Developer ID DMG (`docs/signing.md`, `docs/install.md`);
  `scripts/build-number.sh`: the build number, 1000 plus the commit count (`docs/releasing.md`);
  `scripts/export-public.sh`: how this repository was first published, a single-commit copy of a
  tree with a leak check;
  `scripts/appcast.sh` and `scripts/verify-update-signature.swift`: the Sparkle signature and
  `appcast.xml`; `scripts/sparkle-keygen.swift`: the update key pair. `.github/workflows/release.yml`:
  the release on a pushed tag (`docs/releasing.md`).
- `muesli/AppIcon.icon`: the app icon, an Icon Composer file (one full-bleed 1024 px layer, granola
  bars on beige). macOS 26 masks it to its own shape; for macOS 15 `actool` renders the rounded-square
  `AppIcon.icns` from it. A plain `.appiconset` with its own margin gets put on a grey plate by macOS 26.
- `docs/gateway-api.md`: the gateway contract. `gateway/`: the gateway service.
- `docs/superpowers/`: the original meeting-transcription plan and spec from ora, kept as history. They
  predate the gateway and describe local transcription.
