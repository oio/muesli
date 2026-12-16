# Meeting transcription — design

**Date:** 2026-08-06
**Status:** approved (brainstorm w/ user; informed by a deep read of `anarlog/` — the open-source Hyprnote meeting notetaker)

## Goal

A second, long-running mode next to push-to-talk: the user manually starts a meeting
recording from the menu bar; ora captures **the mic and system audio** (the other
participants coming out of Zoom/Meet/etc.), transcribes both live with the
already-loaded Parakeet model, diarizes the remote side, and appends committed text
to a markdown file as the meeting runs. On stop, an LLM summary and title are
written into the file. Output is a folder of `.md` files (plus optional `.m4a`
audio). No database, no calendar.

## Non-goals (v1)

- Neural AEC (a cheap correlation echo-gate stands in for it)
- Named speaker ID / voice enrollment (WeSpeaker-style embeddings layer on later without architecture changes)
- Pause/resume, meeting auto-detection, auto-resume after crash (the `.md` survives a crash; recording just doesn't restart)
- Calendar integration, database, sync
- Diarizing the mic channel (it is always "You")

## Key decisions (and their anarlog provenance)

| Decision | Rationale |
|---|---|
| System audio via **CoreAudio process tap + private aggregate device** (`CATapDescription`, macOS 14.4+) | What anarlog uses; not ScreenCaptureKit — lower latency, no video pipeline, no screen-recording entitlement. Needs the "System Audio Recording Only" TCC grant. |
| **Two channels end-to-end**: mic = `You`, system = remote | Channel separation gives free, perfect attribution of the local speaker. Diarization is only needed *within* the system channel. |
| STT: existing **Parakeet-TDT via `STTWorker`**, chunk-committed | No engine churn; Parakeet emits token-level timestamps (`ParakeetAlignedToken.start/duration`) which the speaker mapping needs. Live loop = anarlog's VAD-chunking pattern (their whisper path), not their streaming-model path. |
| Diarization: **Sortformer streaming**, `mlx-community/diar_streaming_sortformer_4spk-v2.1-fp16` | Already inside `mlx-audio-swift` (`MLXAudioVAD` product — dependency exists, product just isn't linked). v2.1 is the streaming variant (arrival-order speaker cache); v1 is offline-only. Verified API: `fromPretrained(...)`, `feed(chunk:state:threshold:...) async -> (DiarizationOutput, StreamingState)` with global time offsets. ≤4 speakers per channel. ~250 MB fp16 download on first use. |
| Chunk boundaries: **energy-gated silence detection**, not a VAD model | `MLXAudioVAD` has no lightweight Silero-style VAD (only Sortformer + SmartTurn). Parakeet is robust to imperfect cuts and long chunks are force-cut anyway. |
| Echo handling: **cross-correlation gate**, zero mic blocks that correlate with the speaker channel | anarlog's second line of defense (`local_soniqo_live.rs`) does most of the practical work of AEC for the laptop-speakers case; headphone users never trigger it. |
| Crash safety: **append-only markdown + WAV flushed ~1 s** | anarlog persists transcript deltas continuously and flushes WAV every 1 s. A crash mid-meeting loses at most a few seconds. |
| Summary via existing **`LLMChat`** (user's selected model) at finalize | Transcript is on disk before the LLM runs; a failed call leaves the file summary-less, never transcript-less. |

## Architecture

New files in `ora/` (synchronized folder — no pbxproj edits for sources). One pbxproj
edit: link the `MLXAudioVAD` product. One build-settings edit:
`INFOPLIST_KEY_NSAudioCaptureUsageDescription`.

```
MeetingSession (@MainActor @Observable, owned by Pipeline)
 ├─ MicRecorder (own instance — push-to-talk keeps its own)
 ├─ SystemAudioTap        (new: process tap → 16 kHz mono Float, drain())
 ├─ drive loop (Task, ~250 ms tick)
 │    ├─ drain both channels → EchoGate → SpeechChunker (×2)
 │    ├─ MeetingAudioWriter (stereo WAV, flush ~1 s)
 │    ├─ closed chunk → STTWorker.transcribeAligned() → vocab rules
 │    ├─ system audio → DiarizationWorker.feed() (continuous, independent of chunker)
 │    └─ committed segments → speaker mapping → MeetingTranscriptWriter.append
 └─ finalize: flush chunks → summary+title via LLMChat → rewrite md → WAV→m4a
```

### SystemAudioTap.swift

- `CATapDescription` mono **global tap**, empty process-exclusion list → `AudioHardwareCreateProcessTap`.
- Private aggregate device named `ora-audio-tap` (tap UID in `kAudioAggregateDeviceTapListKey`), `AudioDeviceCreateIOProcIDWithBlock`, `AudioDeviceStart`.
- IOProc: read buffer 0, convert per the tap's ASBD → 16 kHz mono Float32 via `AVAudioConverter` (same lazy-converter + `.noDataNow` pattern as `MicRecorder`), accumulate under a lock. API mirrors `MicRecorder`: `start()/stop()/drain()/currentPeak`, `nonisolated @unchecked Sendable`, zero allocation surprises in the callback.
- The tap's sample rate follows the user's **output** device. On a default-output-device change (observed via the `AudioDevicesObserver` listener pattern), tear down and rebuild the tap.
- **Gotchas imported from anarlog:** (1) filter the device named `ora-audio-tap` out of `AudioDevices.listInputs` so it can never be picked as a mic; (2) the TCC prompt for `kTCCServiceAudioCapture` fires on tap creation while audio is flowing — there is no request API. Info.plist needs `NSAudioCaptureUsageDescription`. If denied → meeting continues **mic-only** with a HUD notice; menu item "Open System Settings" deep-links to the Screen & System Audio Recording pane (`Privacy_ScreenCapture` — where macOS files this toggle).

### MicRecorder (small addition)

`drainSamples()` — returns accumulated samples and clears the buffer, so a
long-running consumer doesn't grow it unboundedly. Push-to-talk paths
(`snapshotSamples`/`stop`) untouched. MeetingSession uses its **own** MicRecorder
instance (second AVCaptureSession on the same device is fine on macOS), so F9/F10
stay fully functional during a meeting.

### EchoGate

Per ~120 ms mic block: cross-correlate against the recent speaker-channel signal
over lags 0–500 ms (coarse steps). Zero the mic block when
`correlation > 0.55 && residualRatio < 0.45 && micRMS > 0.0025 && speakerRMS > 0.01`
(thresholds from anarlog; tunable constants in one place). Prevents remote voices
leaking from laptop speakers into the mic from being transcribed twice as "You".
Applied to the mic **before** the chunker and before the WAV writer's L channel.

### SpeechChunker.swift (one per channel)

Energy-gated commit boundaries, anarlog's Silero parameters adapted:

- Speech threshold: `max(0.004, 3 × rolling noise-floor estimate)` on block RMS.
- Close a chunk after **≥ 0.7 s** below threshold once the chunk holds **≥ 3 s** of audio.
- Force-cut at **30 s**, at the quietest 100 ms window within the last 5 s.
- **0.5 s pre-roll** retained during silence and prepended to the next chunk (onsets aren't clipped).
- Chunks containing no speech at all are dropped (silence is never transcribed).
- Bounded memory: retained audio during silence capped at the pre-roll length.

Commit cadence in practice: every 3–30 s per channel.

### STTWorker (addition)

`transcribeAligned(_ samples:) -> [(text: String, start: Double, end: Double)]?` —
sentence-level segments from the `STTOutput.segments` alignment Parakeet already
produces (currently discarded). Same actor, same serialization guarantees;
push-to-talk `transcribe()` untouched.

### DiarizationWorker.swift (new actor, STTWorker's sibling)

- Owns `SortformerModel` + its `StreamingState`; sole caller of `feed()`.
- `load()` downloads `diar_streaming_sortformer_4spk-v2.1-fp16` on first meeting start (HUD: "downloading diarization model…", same pattern as Parakeet warm-up).
- Drive loop feeds it accumulated system-channel audio in ~5 s blocks; it appends returned `DiarizationSegment`s (already globally time-offset via `framesProcessed`) to a growing list exposed to MeetingSession.
- **Best-effort:** load or inference failure → MeetingSession falls back to plain `Them` labels; the meeting continues.
- MLX/Metal note: diarization and STT now run from two actors. Sortformer chunks are small and fast; if Metal contention appears in practice, both funnel through one serial executor. (Decision deferred to implementation; either is compatible with this design.)

### Speaker mapping (in MeetingSession)

For each committed system-channel sentence (global `[start, end]` = chunk offset +
Parakeet sentence times): assign the diarization speaker with **maximum temporal
overlap**; if no segment overlaps, **inherit the previous speaker** on that channel
(anarlog's anti-flicker rule). Labels: `Speaker 1`–`Speaker 4`. Mic channel is
always `You`. At finalize, if only one remote speaker was ever seen, labels
collapse to `Them`.

### MeetingTranscriptWriter.swift

- File: `<folder>/yyyy-MM-dd HH.mm.md`. Folder defaults to `~/Documents/ora-meetings/` (created on demand), configurable in Settings (`meetingsFolder` in UserDefaults).
- At start: write a header stub (placeholder title `Meeting yyyy-MM-dd HH:mm`, `- Started:` line).
- During: **append** each committed segment as `[hh:mm:ss] Label: text`, merging consecutive same-speaker segments within a 3 s gap into one paragraph. Every append is flushed — a crash leaves a valid transcript up to that second.
- At finalize: atomic rewrite (temp file + rename) inserting the LLM `# Title`, `- Duration:`, and `## Summary` above `## Transcript`.

```markdown
# Weekly sync                     ← LLM title (placeholder until finalize)
- Started: 2026-08-06 14:32
- Duration: 47m
- Model: parakeet-tdt-0.6b-v3 · sortformer-4spk-v2.1

## Summary
…LLM output (key points / decisions / action items)…

## Transcript
[00:00:04] You: Okay, I think we can start…
[00:00:11] Speaker 1: Sounds good. So about the release…
```

### MeetingAudioWriter.swift

Stereo 16-bit 16 kHz WAV during recording (L = gated mic, R = system), header
patched + flushed ~1 s. At finalize: encode to `.m4a` (AAC) next to the `.md` via
AVFoundation, delete the WAV. Setting **"Keep audio recording"** (default **on**;
AAC is a few MB/hour). This is also ground truth for judging transcription quality
while tuning.

### Summary + title (finalize)

One call through the existing `LLMChat` with the user's currently selected model.
`PromptTemplate.meetingSummary(transcript:)` renders a hardcoded system prompt
(structured markdown: key points, decisions, action items — modeled on anarlog's
enhance prompt) that asks for a first-line `# Title`. Mechanics: set
`llm.systemPrompt` to the meeting prompt, stream, then `pipeline.syncSystemPrompt()`
restores the user's preset (the MLX session rebuild this triggers is the documented,
accepted cost of changing `systemPrompt`). Setting **"Generate summary"**
(default on). LLM failure → file keeps placeholder title, gets a
`_Summary unavailable (LLM error)_` line, transcript intact.

### Lifecycle & UI

States: `idle → recording → finalizing → idle`. Independent of `Pipeline.Stage`;
push-to-talk and meetings coexist (STTWorker serializes their model calls).

- **Menu** (AppDelegate): "Start meeting recording" ↔ "Stop meeting (12:34)"; elapsed refreshed via existing `menuNeedsUpdate`. Status-item symbol swaps to a recording state (e.g. `record.circle`) while active.
- **HUD**: persistent `● meeting 12:34` with the existing waveform (level = max of both channels) and the last committed line as the dimmed preview. A 1 s elapsed tick naturally reasserts the meeting HUD after push-to-talk borrows it.
- **Warm-up on start**: ensure Parakeet is loaded (existing `warmUp`) and Sortformer is loaded/downloaded before entering `recording`.
- **Settings** (ContentView, new "Meetings" section): folder picker, "Keep audio recording" toggle, "Generate summary" toggle.

### Error handling

| Failure | Behavior |
|---|---|
| System-audio TCC denied / tap creation fails | Mic-only meeting; HUD notice; settings deep-link in menu |
| Mic fails / no device | System-audio-only meeting; HUD notice |
| Both sources fail | Meeting refuses to start / stops with HUD error |
| One channel stalls mid-meeting | Other channel continues (channels are independent pipelines; WAV side gets silence) |
| Sortformer load/inference error | Plain `Them` labels, meeting continues |
| STT chunk error | Chunk skipped, logged; meeting continues |
| Disk write error | Meeting stops with HUD error; transcript so far preserved |
| LLM summary error | File finalized without summary |
| App crash | `.md` has all committed segments; WAV is valid up to last flush; no auto-resume |

## Testing

Pure-logic units (Swift Testing, `oraTests/` synchronized folder — files auto-added):

- `SpeechChunker`: silence-close, min-duration hold, 30 s force-cut at quietest point, pre-roll carry, silence-only drop, bounded retention.
- `EchoGate`: correlated signal zeroed at known lag; uncorrelated speech untouched; RMS guards.
- Speaker mapping: max-overlap assignment, inherit-on-gap, single-speaker collapse to `Them`.
- `MeetingTranscriptWriter`: line format, same-speaker merge within 3 s, header stub, atomic finalize insertion, filename/folder creation.

Capture, TCC, tap behavior, and end-to-end quality: manual test batch at the end
(AirPods, laptop-speakers echo scenario, output-device switch mid-meeting, F9/F10
during a meeting).
