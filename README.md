# muesli

**Just like Granola: it records your meetings from your Mac, with no bot joining the call, and gives you
the transcript. But open source, and the transcription runs on your own server.**

muesli is a macOS menu-bar app that records a meeting and writes a transcript of it. It records your
microphone and the system audio (the other participants) as two channels, sends the speech in short
chunks to a **muesli gateway** for transcription, and writes a Markdown transcript, the audio and
your screenshots into a folder on your Mac. After the meeting the recording is transcribed once more
by a slower, more accurate model, and that transcript replaces the live one.

It is made by oio for its own team, as a fork of ora that keeps only the
meeting recording and transcription.

- Transcripts, audio and screenshots stay on your Mac. The gateway stores neither audio nor text.
- Remote speakers are told apart (`Speaker 1`, `Speaker 2`…) by a small model that runs on your Mac.
- **⇧⌘7** during a meeting puts a screenshot into the transcript at that moment.
- The app shows no recording or consent notice; telling the other participants is up to you.

## Requirements

- A Mac with Apple Silicon and macOS 15 or newer.
- **A gateway and a personal API key for it.** Nothing is transcribed on the Mac: without a key the
  app records nothing. The default gateway, `https://muesli.oio.party`, is oio's and its keys are
  for the oio team. To use muesli yourself, run the gateway in [`gateway/`](./gateway/README.md)
  (Python standard library only) in front of your own transcription server, and put its URL and a
  key into the app's Settings.
- To build: Xcode 26.3 (the pinned Swift packages resolve with it; see `CLAUDE.md`).

## Install and use

- [`docs/install.md`](./docs/install.md): installing a released build, permissions, connecting to
  the gateway.
- [`docs/guide.md`](./docs/guide.md): what happens during and after a meeting, where the files go,
  the refined transcript, screenshots, updates.

## Build and test

```sh
# the app: compile check, no signing
xcodebuild -project muesli.xcodeproj -scheme muesli -configuration Debug -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build

# the app: unit tests
xcodebuild -project muesli.xcodeproj -scheme muesli -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO test -only-testing:muesliTests

# the gateway: one module at a time (the list is in gateway/README.md)
cd gateway && python3 -B -m unittest tests.test_server
```

`scripts/release.sh --adhoc` builds `dist/muesli-<version>.dmg` for a local test. Releases are made by
GitHub Actions from tags signed with the release key, and the mirror at `https://muesli.oio.party`
serves them to installed copies ([`docs/releasing.md`](./docs/releasing.md),
[`docs/signing.md`](./docs/signing.md)).

## More

- [`CLAUDE.md`](./CLAUDE.md): the architecture, the concurrency rules and the capture gotchas, for
  people and coding agents working on the code.
- [`docs/gateway-api.md`](./docs/gateway-api.md): the contract between the app and the gateway.
- Logs: `log stream --predicate 'subsystem == "studio.oio.muesli"'`.

## Licence

[MIT](./LICENSE), © 2026 oio.studio ltd.
