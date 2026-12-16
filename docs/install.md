# Installing muesli

muesli lives in your menu bar, records your meetings (your microphone and the other people's voices) and
writes a transcript on your Mac. Needs a Mac with Apple Silicon and macOS 15 or newer.

## Install

1. Download `muesli-<version>.dmg` (your team lead shares the link).
2. Open it and drag **muesli** onto **Applications**.
3. Open muesli from Applications. An icon appears in the menu bar (no Dock icon).

If macOS says it can't verify the app (test builds only): right-click muesli > **Open** > **Open**. On
macOS 15 or newer, if that is refused, go to System Settings > Privacy & Security and click **Open Anyway**.

## Updates

muesli keeps itself up to date, without asking. It looks for a new version every 6 hours, downloads it
in the background and installs it as soon as it is idle: never while a meeting is being recorded or
while a finished meeting is still being refined. The app restarts by itself (a second or two) and
shows **muesli has been updated!** with the new version.

- To look right away, choose **Check for Updates…** in the menu.
- While a downloaded update waits for a meeting to end, the menu shows **Restart to Update**. You don't
  need to click it; it is there if you want the update the moment the meeting is over.
- Quitting muesli also installs a downloaded update.

## Permissions

macOS asks the first time you use each one. Say yes to all three:

- **Microphone**: to record your voice.
- **System audio**: to record the other people in the call.
- **Screen recording**: only for screenshots with the hotkey. Without it everything else still works.

You can change them later in System Settings > Privacy & Security.

## Connect to the transcription service

Open **Settings** from the menu-bar icon and fill in:

- **Gateway URL**: already filled in (`https://muesli.oio.party`); leave it as it is
- **API key**: your personal key (the key is stored in your Keychain)

Click **Test connection**. You should see it succeed. If it says the key was rejected, ask for a new one.

## Record a meeting

Click the menu-bar icon and choose start; choose stop when the meeting ends. Wait a moment: the last bits
are transcribed when you stop, and the meeting is saved.

Then muesli sends the recording once more to a slower, more accurate model on the oio server. The small
floating panel says `refining transcript…`; a few minutes later the transcript is replaced by the better
one. You don't have to wait for it: you can start the next meeting, and if it fails, the first transcript
stays. If you quit muesli before it finishes, you keep the first transcript. You can turn this off in
Settings → Meetings.

Screenshots: press **⇧⌘7** during a meeting. The picture of the screen under your mouse is saved and shown
in the transcript at that moment.

## Where your files go

Transcripts, audio and screenshots stay on your Mac, in `~/Documents/muesli-meetings`. Each meeting has
its own folder, named by date, time and the title you typed (for example
`2026-12-15 10.00 Interview with Alex`), with `transcript.md`, `transcript.m4a` and a `screenshots`
folder inside. You can change the folder in Settings.

Nothing is shared. The only thing that leaves your Mac is audio sent to the transcription service: short
pieces during the meeting, and the recording once more after it for the better transcript. The service
keeps neither audio nor text.

## If transcription fails

- The transcript shows `transcription failed` at the affected moments. muesli retries those parts when
  you stop the meeting, and fixes the lines if they work.
- The menu-bar window says **check API key**: open Settings, re-paste the key, Test connection.
- Test connection fails: check your internet and that the Gateway URL is right; the service may also be
  down for a while. Keep recording; the audio is saved and retried at the end.
- Still stuck: tell your team lead what the window said and roughly when.

## Meetings with clients

Recording consent is each person's own responsibility.
