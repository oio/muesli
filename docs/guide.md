# Using muesli

What muesli does during and after a meeting, and where its files go. To install it, see
[`install.md`](./install.md).

## How it works

1. You choose **Start Meeting Recording** in the menu-bar menu and can type a short context line, which
   becomes the transcript's title, and a project (see "Starting a meeting" below).
2. muesli records your microphone and the system audio (the other participants) as two separate channels.
3. Each channel is cut into speech chunks of 3 to 30 seconds. The chunks are sent to the muesli gateway,
   which returns the text. Nothing is transcribed on your Mac.
4. The transcript is written to a folder on your Mac while the meeting runs, and finalized when you
   choose **Stop Meeting**.
5. After the meeting is saved, the recording is transcribed once more with a slower, more accurate model
   (NVIDIA Nemotron 3.5 Transcribe, on the oio server, through the same gateway). When that finishes,
   a few minutes later, it replaces the live transcript. See "Refined transcript" below.
6. Last, a language model on the oio server reads the finished transcript and writes a **recap**, which
   muesli puts at the top of the transcript. See "Recap" below.

Your own speech is labelled `You`. Remote speech is labelled `Speaker 1`, `Speaker 2`… by a small
speaker-recognition model that runs on your Mac (236 MB, downloaded in the background at first launch).
If that model is not ready when a meeting starts, or only one remote speaker is heard, remote speech is
labelled `Them`.

Transcripts and audio stay only on your Mac. There is no shared store. The gateway receives the audio
chunks and, for the recap, the text of the transcript; it stores neither audio nor text. The app shows no recording or consent notice to anyone;
telling the other participants is up to you.

## Setup

1. Install the app: download the signed and notarized DMG (`https://muesli.oio.party/download/latest`,
   see [`docs/install.md`](./install.md)), or build it (see [`CLAUDE.md`](../CLAUDE.md)).
2. Get a personal API key from whoever runs your gateway (for oio's: the oio admin) (the gateway URL defaults to `https://muesli.oio.party`).
3. Open **Settings…** from the menu-bar icon, paste the URL and the key into the **Gateway** section,
   and press **Test connection**. It should say "connected".
4. Optionally pick a microphone, a different folder, and add vocabulary rules for names and words the
   transcriber gets wrong.

The key is stored in the macOS Keychain. The gateway URL must start with `https://`.

## Starting a meeting

**Start Meeting Recording** opens a small panel with two fields, both optional:

- **Context**: a short line such as "Interview with Alex". It becomes the transcript's title and part
  of the meeting folder's name.
- **Project**: which project the meeting belongs to. The field completes from a list that everyone on
  your gateway shares: type the first letters and the rest appears selected, or press ↓ and ↑ to step
  through the projects. If you type a name that is not in the list yet, the meeting gets it and it is
  added to the list, so the next person is offered it too. Capitals do not matter: `Alpha` and `alpha`
  are the same project. The field starts empty every time.

Tab moves between the two fields, Return starts the recording from either of them, and Esc or a click
elsewhere cancels. The list is fetched when the panel opens; without a connection you get the list as
muesli last saw it, and a new name is sent later. The recording never waits for the list.

The project is written into the transcript's header as `- Project: <name>`; with the field left empty
there is no such line. Whoever runs your gateway can remove or rename projects in the list
(`gateway/README.md`, "Projects").

## Permissions

macOS asks for two permissions at the first meeting (and a third when you first take a screenshot):

- **Microphone**, to record what you say.
- **System Audio Recording**, to record the other participants. If you need to change it later, it is
  under System Settings → Privacy & Security → Screen & System Audio Recording; the menu item
  **System Audio Privacy…** opens that pane.

- **Screen Recording**, only for the screenshot hotkey (below). The first press asks for it; after
  allowing it you may have to restart muesli.

muesli does not need Accessibility. If one of the two sources is unavailable, the meeting is recorded
with the other one and the HUD says so.

## Where the files land

The default folder is `~/Documents/muesli-meetings`; you can change it in Settings. Each meeting gets its
own folder there, named by its start time and the context line you typed, for example
`2026-12-15 10.00 Interview with Alex/` (`2026-12-15 10.00 Meeting/` without a context line). It holds:

- `transcript.md`, the transcript.
- `transcript.m4a`, the audio (stereo AAC: left is your microphone, right is the system audio),
  when **Keep audio recording** is on.
- `screenshots/`, the screenshots you took, for example `screenshots/00.12.34-1.png`.

Meetings recorded with an earlier version (loose `.md` and `.m4a` files) stay where they are.

The transcript looks like this:

```markdown
# Interview with Alex
- Started: 2026-12-15 10:00
- Project: alpha
- Duration: 42m
- Model: nemotron-3.5-transcribe-30b-a4b-nvfp4 · sortformer-4spk-v2.1

## Recap

Alex walked through the onboarding work so far and the two of you agreed on the launch date.

### Topics

**Launch date**
- The launch moves to 12 January, after the QA round

### Decisions

- Launch on 12 January

### Action items

**You**
- [ ] Send Alex the QA checklist

## Transcript

[00:00:04] You: Thanks for making the time.

[00:00:07] Speaker 1: Happy to. Where do you want to start?
```

If the gateway cannot be reached, muesli retries. A part that still fails is marked in the transcript,
for example `[00:12:30] … transcription failed (Them, 18 s) …`, and is tried again from the recorded
audio when the meeting stops. If parts are still missing at the end, the audio is kept even when
**Keep audio recording** is off, so nothing that was said is lost. If the gateway rejects your key,
muesli stops sending and asks you to check the key in Settings.

## Refined transcript

The live transcript is made by a fast model (Parakeet) so you can follow along. When the meeting is saved,
muesli sends the recording to the gateway again, in pieces of 20 minutes, to be transcribed by NVIDIA
Nemotron 3.5 Transcribe, which misses far less speech on long, multilingual meetings with several
speakers. The model runs on the oio server; nothing is downloaded to your Mac.

- The floating panel shows `refining transcript 1/3…` while it runs (you can put it away with its
  minimize button). It takes a few minutes per hour of meeting, longer if others are in the queue. You
  can start the next meeting meanwhile.
- When it is done, `transcript.md` is replaced and its `- Model:` line says
  `nemotron-3.5-transcribe-30b-a4b-nvfp4`. Speaker labels and screenshots are kept.
- If it fails for any reason (server down, no network, the server working on one piece for more than
  30 minutes), the live transcript stays as it is. If you quit muesli while it runs, the same. Waiting
  in the queue behind others does not count toward the 30 minutes.
- If you edit `transcript.md` while it runs, your edit is kept and the refined version is saved next to
  it as `transcript (refined).md`.
- Turn it off in Settings → Meetings → **Refine transcript with Nemotron after the meeting**.

## Recap

The transcript starts with a recap, so you do not have to read an hour of text to know what happened:
a summary of a few sentences, then the topics with their main points, the decisions, the open questions
and the action items by owner (as checkboxes). A section with nothing in it is left out. It is written
in the language of the meeting. People are named as the transcript labels them (`You`, `Speaker 1`…),
or by name when the conversation makes it clear. There are no statistics about who talked how much.

- The recap is written by a language model on the oio server, from the text of the transcript, which
  muesli sends through the gateway. Nothing of it is stored there. Like any such model it can get
  things wrong: the transcript below it is the record.
- It is made when the transcript is final: after the refinement, or right after the meeting if the
  refinement is off or failed. It usually appears a few minutes later; longer when the server is busy.
  The floating panel says `recap added ✓`. You can start the next meeting meanwhile.
- It is added to `transcript.md` as a `## Recap` section above `## Transcript`. If you have edited the
  transcript in the meantime, your changes stay.
- If it fails for any reason (server down, no network), the transcript simply has no recap. If you quit
  muesli before it arrives, the same. Meetings with almost nothing said get none.
- A very long meeting (well over an hour of talk) is too much for the model to read whole: the recap is
  then made from the start, the middle and the end of the meeting, and says so in its last line.
- Turn it off in Settings → Meetings → **Add a recap at the top of the transcript**.

## Screenshots

During a meeting, press **⇧⌘7** (or **Take Screenshot** in the menu bar menu) to save a screenshot of the
display under your mouse and add it to the transcript at that moment, so the transcript shows the slide or
document next to what was said. Change the shortcut in Settings → Screenshots. Outside a meeting the
shortcut does nothing but show a hint.

Screenshots are PNG files in the meeting's `screenshots` folder, named by the time in the meeting at
which you pressed the key, and the transcript has a line like
`[00:12:34] Screenshot: ![Screenshot](<screenshots/00.12.34-1.png>)` that Markdown viewers show as the image. They stay on your Mac, like the transcript.

During a meeting the transcript is saved continuously and the audio is kept as a `.wav` next to it, so a
crash leaves both usable. The `.wav` is replaced by the `.m4a` (or removed) when the meeting is finalized.

## Updates

muesli updates itself, without asking. It looks for a newer version every 6 hours (not while a meeting
is being recorded), downloads it in the background and installs it when muesli is idle: no meeting
starting, recording or being finalized, no refinement or recap running, and nobody typing in Settings or in the
meeting-name prompt. Then it restarts by itself and shows **muesli has been updated!** with the new
version. A recording is never interrupted for an update.

**Check for Updates…** in the menu looks right away. While a downloaded update waits, the menu item
reads **Restart to Update (x.y.z)**; choosing it installs the update at once, unless a meeting, a
refinement or a recap is still running. Quitting muesli installs a downloaded update too. If an update cannot be
installed silently (for example muesli is in a folder you cannot write to), muesli tells you and the
menu shows **Install Update**, which opens a window that asks.

Updates are downloaded from `https://muesli.oio.party` and are accepted only if they carry oio's update
signature. A build you made yourself in Debug does not update.
