# Meeting Transcription Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Manual start/stop meeting recording in ora: dual-channel capture (mic + system audio via CoreAudio process tap), live local transcription (Parakeet via `STTWorker`), live diarization of the remote channel (Sortformer v2.1 via `MLXAudioVAD`), crash-safe incremental markdown output, LLM summary + title at finalize.

**Architecture:** A `MeetingSession` orchestrator (owned by `Pipeline`, like `midi`) runs a ~250 ms drive loop that drains two audio sources, echo-gates the mic, chunks each channel on silence boundaries, dispatches chunks to the existing `STTWorker`, feeds system audio to a new `DiarizationWorker` actor, and appends committed segments to a markdown file. Finalize runs the summary through the existing `LLMChat`. Spec: `docs/superpowers/specs/2026-08-06-meeting-transcription-design.md`.

**Tech Stack:** Swift, AVFoundation/CoreAudio (process tap: `CATapDescription` + `AudioHardwareCreateProcessTap` + private aggregate device), MLX (`MLXAudioSTT` Parakeet, `MLXAudioVAD` Sortformer), Swift Testing.

## Global Constraints

- Target sets `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`. New audio-thread / pure-logic types must be explicitly `nonisolated` (see `MicRecorder.swift` for the pattern). New code must be Sendable-clean.
- `ora/` and `oraTests/` are **synchronized folders** — new `.swift` files are auto-added; NEVER edit `project.pbxproj` to register sources. pbxproj edits are ONLY for the `MLXAudioVAD` product link and the `INFOPLIST_KEY_NSAudioCaptureUsageDescription` build setting (Task 1).
- All audio internally is **16 kHz mono Float32**; `MicRecorder.sampleRate == 16_000`.
- Never call Parakeet `generate()` on the main actor or outside `STTWorker`. Never run Sortformer outside `DiarizationWorker`.
- Diarization model id (exact): `mlx-community/diar_streaming_sortformer_4spk-v2.1-fp16`.
- Compile check: `xcodebuild -project ora.xcodeproj -scheme ora -configuration Debug -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO CODE_SIGN_IDENTITY="" build`
- Tests: `xcodebuild test -project ora.xcodeproj -scheme ora -destination 'platform=macOS'` (narrow with `-only-testing:oraTests/<SuiteName>`).
- Commit after every task. Commit messages end with `Co-Authored-By: Claude Fable 5 <noreply@anthropic.com>`.
- Do not commit the `anarlog/` directory (untracked reference repo).

---

### Task 1: Wiring — link MLXAudioVAD, add system-audio usage description

**Files:**
- Modify: `ora.xcodeproj/project.pbxproj`

**Interfaces:**
- Produces: `import MLXAudioVAD` compiles in the app target; Info.plist gains `NSAudioCaptureUsageDescription`.

- [ ] **Step 1: Add the MLXAudioVAD product dependency to the pbxproj**

Pick two fresh 24-hex object IDs not present in the file (verify each with `grep -c '<ID>' project.pbxproj` → 0). The instructions below use `0C5F6B702F956E2A003AECB9` (productRef) and `0C5F6B712F956E2A003AECB9` (build file); replace if taken.

Four edits, each mirroring the existing `MLXAudioSTT` entries:

1. `PBXBuildFile` section (near line 10):
```
		0C5F6B712F956E2A003AECB9 /* MLXAudioVAD in Frameworks */ = {isa = PBXBuildFile; productRef = 0C5F6B702F956E2A003AECB9 /* MLXAudioVAD */; };
```
2. Frameworks build phase `files` list (near line 39, next to `MLXAudioSTT in Frameworks`):
```
				0C5F6B712F956E2A003AECB9 /* MLXAudioVAD in Frameworks */,
```
3. The app target's `packageProductDependencies` list (near line 93 — the one that already contains `MLXAudioSTT`, NOT the second list at line ~120):
```
				0C5F6B702F956E2A003AECB9 /* MLXAudioVAD */,
```
4. `XCSwiftPackageProductDependency` section (near line 507):
```
		0C5F6B702F956E2A003AECB9 /* MLXAudioVAD */ = {
			isa = XCSwiftPackageProductDependency;
			package = 0C5F6B502F956E2A003AECB9 /* XCRemoteSwiftPackageReference "mlx-audio-swift" */;
			productName = MLXAudioVAD;
		};
```

- [ ] **Step 2: Add the usage-description build setting**

In BOTH target build configurations (Debug and Release — near lines 360 and 396, right next to `INFOPLIST_KEY_NSMicrophoneUsageDescription`), add:
```
				INFOPLIST_KEY_NSAudioCaptureUsageDescription = "Ora records system audio during meeting recordings so it can transcribe the other participants.";
```

- [ ] **Step 3: Verify the link works**

Append `import MLXAudioVAD` temporarily to `ora/STTWorker.swift`, run the compile check command from Global Constraints. Expected: BUILD SUCCEEDED. Remove the temporary import (Task 6 adds the real one).

- [ ] **Step 4: Commit**

```bash
git add ora.xcodeproj/project.pbxproj
git commit -m "Link MLXAudioVAD and declare NSAudioCaptureUsageDescription"
```

---

### Task 2: SpeechChunker — energy-gated commit boundaries

**Files:**
- Create: `ora/SpeechChunker.swift`
- Test: `oraTests/SpeechChunkerTests.swift`

**Interfaces:**
- Produces:
  - `struct SpeechChunk: Sendable, Equatable { let samples: [Float]; let startSample: Int }` (`startSample` = global sample offset of `samples[0]` since the chunker was created)
  - `nonisolated final class SpeechChunker { init(config: Config = .init()); func append(_ block: [Float]) -> [SpeechChunk]; func flush() -> SpeechChunk? }`
  - `SpeechChunker.Config` fields used by tests/tuning: `absoluteFloor: Float = 0.004`, `noiseFactor: Float = 3`, `closeSilence: Double = 0.7`, `minChunk: Double = 3.0`, `maxChunk: Double = 30.0`, `preRoll: Double = 0.5`, `quietSearchWindow: Double = 5.0`, `sampleRate: Int = 16_000`, `frameLen: Int = 1_600`
- Consumed by: `MeetingSession` (Task 10).

- [ ] **Step 1: Write the failing tests**

`oraTests/SpeechChunkerTests.swift`:

```swift
//
//  SpeechChunkerTests.swift
//  oraTests
//

import Foundation
import Testing
@testable import ora

private func tone(seconds: Double, amplitude: Float = 0.3, rate: Int = 16_000) -> [Float] {
    (0..<Int(seconds * Double(rate))).map { amplitude * sin(Float($0) * 0.2) }
}

private func silence(seconds: Double, rate: Int = 16_000) -> [Float] {
    [Float](repeating: 0, count: Int(seconds * Double(rate)))
}

struct SpeechChunkerTests {
    @Test func speechThenSilenceClosesOneChunk() {
        let c = SpeechChunker()
        var chunks = c.append(tone(seconds: 4))
        chunks += c.append(silence(seconds: 1.5))
        #expect(chunks.count == 1)
        #expect(chunks[0].startSample == 0)
        // Contains at least the 4 s of speech (may include trailing silence).
        #expect(chunks[0].samples.count >= 4 * 16_000)
    }

    @Test func shortSpeechIsHeldUntilMinChunk() {
        let c = SpeechChunker()
        var chunks = c.append(tone(seconds: 1))       // below minChunk (3 s)
        chunks += c.append(silence(seconds: 1))
        #expect(chunks.isEmpty)                        // still buffered
        let flushed = c.flush()
        #expect(flushed != nil)
        #expect(flushed!.samples.count >= 16_000)
    }

    @Test func forceCutAtMaxChunkLosesNoSamples() {
        var cfg = SpeechChunker.Config()
        cfg.maxChunk = 10                              // small for the test
        let c = SpeechChunker(config: cfg)
        let input = tone(seconds: 25)
        var emitted: [SpeechChunk] = []
        // Feed in 0.25 s blocks like the drive loop does.
        let block = 4_000
        var i = 0
        while i < input.count {
            emitted += c.append(Array(input[i..<min(i + block, input.count)]))
            i += block
        }
        if let tail = c.flush() { emitted.append(tail) }
        #expect(emitted.count >= 2)
        // No chunk exceeds maxChunk + one analysis frame of slack.
        for ch in emitted { #expect(ch.samples.count <= 10 * 16_000 + 1_600) }
        // Chunks are contiguous: each startSample == previous start + previous count.
        for pair in zip(emitted, emitted.dropFirst()) {
            #expect(pair.1.startSample == pair.0.startSample + pair.0.samples.count)
        }
        // Total samples reassemble the input exactly.
        #expect(emitted.map(\.samples.count).reduce(0, +) == input.count)
    }

    @Test func pureSilenceEmitsNothingAndStaysBounded() {
        let c = SpeechChunker()
        var chunks: [SpeechChunk] = []
        for _ in 0..<40 { chunks += c.append(silence(seconds: 1)) }  // 40 s of silence
        #expect(chunks.isEmpty)
        #expect(c.flush() == nil)                      // no speech ever seen
        #expect(c.bufferedSampleCount <= Int(0.5 * 16_000) + 1_600)  // preRoll + a frame
    }

    @Test func preRollPreservesOnsetAfterLongSilence() {
        let c = SpeechChunker()
        _ = c.append(silence(seconds: 5))
        var chunks = c.append(tone(seconds: 4))
        chunks += c.append(silence(seconds: 1.5))
        #expect(chunks.count == 1)
        // Chunk starts at most preRoll+frame before the 5 s mark, never at 0.
        let onset = 5 * 16_000
        #expect(chunks[0].startSample >= onset - Int(0.5 * 16_000) - 1_600)
        #expect(chunks[0].startSample < onset)
    }
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `xcodebuild test -project ora.xcodeproj -scheme ora -destination 'platform=macOS' -only-testing:oraTests/SpeechChunkerTests`
Expected: FAIL — `SpeechChunker` not found.

- [ ] **Step 3: Implement `ora/SpeechChunker.swift`**

```swift
//
//  SpeechChunker.swift
//  ora
//
//  Energy-gated speech chunk boundaries for meeting transcription. Splits a
//  continuous 16 kHz stream into 3–30 s chunks at silence, so each chunk can
//  be transcribed once and committed as final. Deliberately not a VAD model:
//  Parakeet tolerates imperfect cuts, and long chunks are force-cut anyway.
//  Parameters adapted from anarlog's Silero chunking policy.
//

import Foundation

nonisolated struct SpeechChunk: Sendable, Equatable {
    let samples: [Float]
    /// Global sample offset of `samples[0]` since the chunker was created.
    let startSample: Int
}

nonisolated final class SpeechChunker {
    struct Config: Sendable {
        var sampleRate = 16_000
        var frameLen = 1_600                 // 100 ms analysis frames
        var absoluteFloor: Float = 0.004     // RMS below this is never speech
        var noiseFactor: Float = 3           // speech = RMS > noiseFactor × floor
        var closeSilence = 0.7               // s of silence that closes a chunk
        var minChunk = 3.0                   // s before a silence-close is allowed
        var maxChunk = 30.0                  // s hard cut
        var preRoll = 0.5                    // s retained during silence
        var quietSearchWindow = 5.0          // s tail searched for quietest cut
    }

    private let cfg: Config
    private var buf: [Float] = []
    private var bufStart = 0                 // global offset of buf[0]
    private var processedFrames = 0          // analysis frames consumed from buf
    private var frameRMS: [Float] = []       // one entry per processed frame
    private var hasSpeech = false
    private var silenceFrames = 0
    private var noiseFloor: Float = 0.002

    init(config: Config = .init()) { cfg = config }

    var bufferedSampleCount: Int { buf.count }

    func append(_ block: [Float]) -> [SpeechChunk] {
        buf.append(contentsOf: block)
        var out: [SpeechChunk] = []
        while (processedFrames + 1) * cfg.frameLen <= buf.count {
            let lo = processedFrames * cfg.frameLen
            let frame = buf[lo..<(lo + cfg.frameLen)]
            processedFrames += 1
            let rms = SpeechChunker.rms(frame)
            frameRMS.append(rms)
            let threshold = max(cfg.absoluteFloor, cfg.noiseFactor * noiseFloor)
            if rms >= threshold {
                hasSpeech = true
                silenceFrames = 0
            } else {
                silenceFrames += 1
                noiseFloor = 0.95 * noiseFloor + 0.05 * rms
            }
            if let chunk = evaluateBoundary() { out.append(chunk) }
        }
        return out
    }

    /// Emit whatever is pending (meeting stop). Nil if no speech was ever seen.
    func flush() -> SpeechChunk? {
        defer { resetKeepingTail(at: buf.count) }
        guard hasSpeech, !buf.isEmpty else { return nil }
        return SpeechChunk(samples: buf, startSample: bufStart)
    }

    private func evaluateBoundary() -> SpeechChunk? {
        let frameDur = Double(cfg.frameLen) / Double(cfg.sampleRate)
        let duration = Double(processedFrames) * frameDur

        if !hasSpeech {
            // Bounded retention during silence: keep only preRoll.
            let keepFrames = Int(cfg.preRoll / frameDur)
            if processedFrames > keepFrames {
                let dropFrames = processedFrames - keepFrames
                let dropSamples = dropFrames * cfg.frameLen
                buf.removeFirst(dropSamples)
                bufStart += dropSamples
                processedFrames -= dropFrames
                frameRMS.removeFirst(dropFrames)
            }
            return nil
        }

        if duration >= cfg.maxChunk {
            // Force-cut at the quietest frame within the trailing window.
            let searchFrames = min(processedFrames, Int(cfg.quietSearchWindow / frameDur))
            let searchStart = processedFrames - searchFrames
            var cutFrame = processedFrames
            var quietest = Float.greatestFiniteMagnitude
            for f in searchStart..<processedFrames where frameRMS[f] < quietest {
                quietest = frameRMS[f]
                cutFrame = f + 1
            }
            return emit(upToFrame: cutFrame)
        }

        if Double(silenceFrames) * frameDur >= cfg.closeSilence, duration >= cfg.minChunk {
            return emit(upToFrame: processedFrames)
        }
        return nil
    }

    private func emit(upToFrame cutFrame: Int) -> SpeechChunk {
        let cut = cutFrame * cfg.frameLen
        let chunk = SpeechChunk(samples: Array(buf[..<cut]), startSample: bufStart)
        resetKeepingTail(at: cut)
        return chunk
    }

    private func resetKeepingTail(at cut: Int) {
        let tail = Array(buf[min(cut, buf.count)...])
        bufStart += cut
        buf = tail
        let tailFrames = frameRMS.count - cut / cfg.frameLen
        frameRMS = tailFrames > 0 ? Array(frameRMS.suffix(tailFrames)) : []
        processedFrames = frameRMS.count
        let threshold = max(cfg.absoluteFloor, cfg.noiseFactor * noiseFloor)
        hasSpeech = frameRMS.contains { $0 >= threshold }
        silenceFrames = frameRMS.reversed().prefix { $0 < threshold }.count
    }

    private static func rms(_ samples: ArraySlice<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for s in samples { sum += s * s }
        return (sum / Float(samples.count)).squareRoot()
    }
}
```

- [ ] **Step 4: Run tests to verify they pass**

Run: `xcodebuild test ... -only-testing:oraTests/SpeechChunkerTests`
Expected: 5 PASS. If `forceCutAtMaxChunkLosesNoSamples` fails on contiguity, check `resetKeepingTail`'s frame accounting (`cut` must be a multiple of `frameLen` — it is, since cuts happen at frame boundaries).

- [ ] **Step 5: Commit**

```bash
git add ora/SpeechChunker.swift oraTests/SpeechChunkerTests.swift
git commit -m "SpeechChunker: energy-gated chunk boundaries for meeting STT"
```

---

### Task 3: EchoGate — correlation gate against speaker leakage

**Files:**
- Create: `ora/EchoGate.swift`
- Test: `oraTests/EchoGateTests.swift`

**Interfaces:**
- Produces: `nonisolated final class EchoGate { init(config: Config = .init()); func process(mic: [Float], speaker: [Float]) -> [Float] }` — returns the mic block, zeroed when it is judged to be speaker leakage. Caller feeds every mic/speaker drain pair in order.
- Consumed by: `MeetingSession` (Task 10).

- [ ] **Step 1: Write the failing tests**

`oraTests/EchoGateTests.swift`:

```swift
//
//  EchoGateTests.swift
//  oraTests
//

import Foundation
import Testing
@testable import ora

struct EchoGateTests {
    private func speech(_ n: Int, seed: Float = 0.13) -> [Float] {
        // Deterministic pseudo-speech: sum of two sines, amplitude 0.3.
        (0..<n).map { 0.2 * sin(Float($0) * seed) + 0.1 * sin(Float($0) * 0.031) }
    }

    @Test func delayedLeakageIsZeroed() {
        let gate = EchoGate()
        let spk = speech(16_000)
        // Mic hears the speaker signal 1000 samples late at 30% amplitude.
        let lag = 1_000
        var mic = [Float](repeating: 0, count: 16_000)
        for i in lag..<mic.count { mic[i] = 0.3 * spk[i - lag] }
        _ = gate.process(mic: [], speaker: spk)          // prime history
        let out = gate.process(mic: mic, speaker: [])
        #expect(out.allSatisfy { $0 == 0 })
    }

    @Test func independentSpeechPassesThrough() {
        let gate = EchoGate()
        let spk = speech(16_000, seed: 0.13)
        let mic = speech(16_000, seed: 0.41)             // different signal
        _ = gate.process(mic: [], speaker: spk)
        let out = gate.process(mic: mic, speaker: [])
        #expect(out == mic)
    }

    @Test func quietSpeakerNeverTriggersGate() {
        let gate = EchoGate()
        let spk = [Float](repeating: 0.0001, count: 16_000)  // below speakerRMSFloor
        let mic = speech(16_000)
        _ = gate.process(mic: [], speaker: spk)
        let out = gate.process(mic: mic, speaker: [])
        #expect(out == mic)
    }

    @Test func quietMicPassesThroughUntouched() {
        let gate = EchoGate()
        let spk = speech(16_000)
        let mic = [Float](repeating: 0.0001, count: 16_000)  // below micRMSFloor
        _ = gate.process(mic: [], speaker: spk)
        let out = gate.process(mic: mic, speaker: [])
        #expect(out == mic)
    }
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `xcodebuild test ... -only-testing:oraTests/EchoGateTests`
Expected: FAIL — `EchoGate` not found.

- [ ] **Step 3: Implement `ora/EchoGate.swift`**

```swift
//
//  EchoGate.swift
//  ora
//
//  Cheap stand-in for AEC during meeting capture: when the user is on laptop
//  speakers, the remote participants' voices leak into the mic and would be
//  transcribed twice (and attributed to "You"). Cross-correlate each mic
//  block against the recent speaker signal over a range of lags; if the mic
//  is mostly a delayed copy of the speaker, zero it. Headphone users never
//  trigger this. Thresholds adapted from anarlog's soniqo-live echo gate.
//

import Foundation

nonisolated final class EchoGate {
    struct Config: Sendable {
        var maxLagSamples = 8_000            // search up to 500 ms of delay
        var lagStep = 80                     // 5 ms steps
        var corrThreshold: Float = 0.55      // normalized |correlation| that trips the gate
        var micRMSFloor: Float = 0.0025
        var speakerRMSFloor: Float = 0.01
    }

    private let cfg: Config
    private var speakerHistory: [Float] = []

    init(config: Config = .init()) { cfg = config }

    func process(mic: [Float], speaker: [Float]) -> [Float] {
        speakerHistory.append(contentsOf: speaker)
        let cap = cfg.maxLagSamples + 32_000     // lag range + 2 s of signal
        if speakerHistory.count > cap {
            speakerHistory.removeFirst(speakerHistory.count - cap)
        }
        guard !mic.isEmpty else { return mic }
        guard rms(mic[...]) >= cfg.micRMSFloor else { return mic }
        let historyTail = speakerHistory.suffix(mic.count + cfg.maxLagSamples)
        guard rms(historyTail) >= cfg.speakerRMSFloor else { return mic }

        var best: Float = 0
        var lag = 0
        while lag <= cfg.maxLagSamples {
            // mic[i] vs speaker signal `lag` samples earlier.
            let offset = speakerHistory.count - mic.count - lag
            if offset < 0 { break }
            let c = abs(normalizedCorrelation(mic, speakerHistory, offset: offset))
            if c > best { best = c }
            if best >= cfg.corrThreshold { break }
            lag += cfg.lagStep
        }
        if best >= cfg.corrThreshold {
            return [Float](repeating: 0, count: mic.count)
        }
        return mic
    }

    private func normalizedCorrelation(_ a: [Float], _ b: [Float], offset: Int) -> Float {
        var dot: Float = 0, ea: Float = 0, eb: Float = 0
        for i in 0..<a.count {
            let x = a[i], y = b[offset + i]
            dot += x * y
            ea += x * x
            eb += y * y
        }
        let denom = (ea * eb).squareRoot()
        return denom > 1e-9 ? dot / denom : 0
    }

    private func rms<S: Sequence>(_ s: S) -> Float where S.Element == Float {
        var sum: Float = 0, n = 0
        for v in s { sum += v * v; n += 1 }
        return n > 0 ? (sum / Float(n)).squareRoot() : 0
    }
}
```

- [ ] **Step 4: Run tests to verify they pass**

Run: `xcodebuild test ... -only-testing:oraTests/EchoGateTests`
Expected: 4 PASS. If `delayedLeakageIsZeroed` fails, print `best` — a pure delayed copy should correlate ≈1.0 at the right lag; check the offset arithmetic.

- [ ] **Step 5: Commit**

```bash
git add ora/EchoGate.swift oraTests/EchoGateTests.swift
git commit -m "EchoGate: correlation gate against speaker leakage into the mic"
```

---

### Task 4: SpeakerMapper — diarization spans → sentence labels

**Files:**
- Create: `ora/SpeakerMapper.swift`
- Test: `oraTests/SpeakerMapperTests.swift`

**Interfaces:**
- Produces:
  - `struct SpeakerSpan: Sendable, Equatable { var start: Double; var end: Double; var speaker: Int }` (times in seconds, global meeting clock)
  - `nonisolated enum SpeakerMapper { static func speaker(forStart: Double, end: Double, in: [SpeakerSpan], previous: Int?) -> Int? }` — max-overlap assignment; no overlap → `previous`; both empty → nil.
- Consumed by: `DiarizationWorker` (Task 7) emits `[SpeakerSpan]`; `MeetingSession` (Task 10) calls `speaker(forStart:end:in:previous:)`.

- [ ] **Step 1: Write the failing tests**

`oraTests/SpeakerMapperTests.swift`:

```swift
//
//  SpeakerMapperTests.swift
//  oraTests
//

import Testing
@testable import ora

struct SpeakerMapperTests {
    let spans = [
        SpeakerSpan(start: 0, end: 10, speaker: 0),
        SpeakerSpan(start: 10, end: 14, speaker: 1),
        SpeakerSpan(start: 14, end: 30, speaker: 0),
    ]

    @Test func picksMaxOverlapSpeaker() {
        // Sentence 9–13 s: 1 s of speaker 0, 3 s of speaker 1.
        #expect(SpeakerMapper.speaker(forStart: 9, end: 13, in: spans, previous: nil) == 1)
    }

    @Test func fullyInsideSpan() {
        #expect(SpeakerMapper.speaker(forStart: 2, end: 5, in: spans, previous: nil) == 0)
    }

    @Test func gapInheritsPrevious() {
        #expect(SpeakerMapper.speaker(forStart: 40, end: 45, in: spans, previous: 1) == 1)
    }

    @Test func gapWithoutPreviousIsNil() {
        #expect(SpeakerMapper.speaker(forStart: 40, end: 45, in: spans, previous: nil) == nil)
    }

    @Test func emptySpansInheritPrevious() {
        #expect(SpeakerMapper.speaker(forStart: 0, end: 1, in: [], previous: 2) == 2)
    }
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `xcodebuild test ... -only-testing:oraTests/SpeakerMapperTests`
Expected: FAIL — types not found.

- [ ] **Step 3: Implement `ora/SpeakerMapper.swift`**

```swift
//
//  SpeakerMapper.swift
//  ora
//
//  Maps diarization speaker spans onto transcribed sentences by temporal
//  overlap. "Inherit previous on gap" is anarlog's anti-flicker rule: brief
//  misalignments between the diarizer and the STT timestamps must not make
//  labels jump around.
//

import Foundation

nonisolated struct SpeakerSpan: Sendable, Equatable {
    var start: Double
    var end: Double
    var speaker: Int
}

nonisolated enum SpeakerMapper {
    static func speaker(forStart start: Double, end: Double,
                        in spans: [SpeakerSpan], previous: Int?) -> Int? {
        var overlapBySpeaker: [Int: Double] = [:]
        for span in spans {
            let o = min(end, span.end) - max(start, span.start)
            if o > 0 { overlapBySpeaker[span.speaker, default: 0] += o }
        }
        if let best = overlapBySpeaker.max(by: { $0.value < $1.value }) {
            return best.key
        }
        return previous
    }
}
```

- [ ] **Step 4: Run tests to verify they pass**

Run: `xcodebuild test ... -only-testing:oraTests/SpeakerMapperTests`
Expected: 5 PASS.

- [ ] **Step 5: Commit**

```bash
git add ora/SpeakerMapper.swift oraTests/SpeakerMapperTests.swift
git commit -m "SpeakerMapper: max-overlap speaker assignment with inherit-on-gap"
```

---

### Task 5: MeetingTranscriptWriter — crash-safe incremental markdown

**Files:**
- Create: `ora/MeetingTranscriptWriter.swift`
- Test: `oraTests/MeetingTranscriptWriterTests.swift`

**Interfaces:**
- Produces:
  ```swift
  nonisolated final class MeetingTranscriptWriter {
      let fileURL: URL
      var segments: [Segment] = []                   // in-memory mirror; MeetingSession rewrites labels at finalize
      struct Segment: Sendable, Equatable { var start: Double; var end: Double; var label: String; var text: String }
      init(folder: URL, date: Date) throws           // creates folder + stub file
      func append(start: Double, end: Double, label: String, text: String) throws
      func finalize(title: String?, summaryMarkdown: String?, duration: TimeInterval, modelLine: String) throws
      var transcriptPlainText: String { get }         // "Label: text" lines for the LLM prompt
      static func hms(_ t: Double) -> String          // "00:12:05"
  }
  ```
- Consumed by: `MeetingSession` (Task 10).

- [ ] **Step 1: Write the failing tests**

`oraTests/MeetingTranscriptWriterTests.swift`:

```swift
//
//  MeetingTranscriptWriterTests.swift
//  oraTests
//

import Foundation
import Testing
@testable import ora

struct MeetingTranscriptWriterTests {
    private func makeWriter() throws -> MeetingTranscriptWriter {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ora-writer-tests-\(UUID().uuidString)")
        var comps = DateComponents()
        (comps.year, comps.month, comps.day, comps.hour, comps.minute) = (2026, 8, 6, 14, 32)
        let date = Calendar.current.date(from: comps)!
        return try MeetingTranscriptWriter(folder: dir, date: date)
    }

    @Test func createsStubFileWithHeader() throws {
        let w = try makeWriter()
        let content = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(w.fileURL.lastPathComponent == "2026-08-06 14.32.md")
        #expect(content.contains("# Meeting 2026-08-06 14:32"))
        #expect(content.contains("- Started: 2026-08-06 14:32"))
        #expect(content.contains("## Transcript"))
    }

    @Test func appendWritesTimestampedLine() throws {
        let w = try makeWriter()
        try w.append(start: 4, end: 9, label: "You", text: "Okay, let's start.")
        let content = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(content.contains("[00:00:04] You: Okay, let's start."))
    }

    @Test func mergesSameSpeakerWithinGap() throws {
        let w = try makeWriter()
        try w.append(start: 4, end: 9, label: "You", text: "First sentence.")
        try w.append(start: 10, end: 12, label: "You", text: "Second sentence.")   // 1 s gap
        let content = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(content.contains("[00:00:04] You: First sentence. Second sentence."))
        #expect(!content.contains("[00:00:10]"))
    }

    @Test func newParagraphOnSpeakerChangeOrLongGap() throws {
        let w = try makeWriter()
        try w.append(start: 4, end: 9, label: "You", text: "Mine.")
        try w.append(start: 10, end: 12, label: "Speaker 1", text: "Theirs.")
        try w.append(start: 30, end: 31, label: "Speaker 1", text: "Later.")       // 18 s gap
        let content = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(content.contains("[00:00:04] You: Mine."))
        #expect(content.contains("[00:00:10] Speaker 1: Theirs."))
        #expect(content.contains("[00:00:30] Speaker 1: Later."))
    }

    @Test func finalizeInsertsTitleSummaryDurationAndSortsSegments() throws {
        let w = try makeWriter()
        try w.append(start: 10, end: 12, label: "Speaker 1", text: "Out of order.")
        try w.append(start: 4, end: 9, label: "You", text: "First actually.")
        try w.finalize(title: "Weekly sync", summaryMarkdown: "- decided things",
                       duration: 2820, modelLine: "parakeet · sortformer")
        let content = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(content.hasPrefix("# Weekly sync"))
        #expect(content.contains("- Duration: 47m"))
        #expect(content.contains("- Model: parakeet · sortformer"))
        #expect(content.contains("## Summary"))
        #expect(content.contains("- decided things"))
        let youIdx = content.range(of: "[00:00:04] You:")!.lowerBound
        let themIdx = content.range(of: "[00:00:10] Speaker 1:")!.lowerBound
        #expect(youIdx < themIdx)                          // sorted at finalize
    }

    @Test func finalizeWithoutSummaryKeepsPlaceholderTitle() throws {
        let w = try makeWriter()
        try w.append(start: 1, end: 2, label: "You", text: "Hi.")
        try w.finalize(title: nil, summaryMarkdown: nil, duration: 65, modelLine: "m")
        let content = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(content.hasPrefix("# Meeting 2026-08-06 14:32"))
        #expect(content.contains("- Duration: 1m"))
        #expect(!content.contains("## Summary"))
    }

    @Test func collidingFilenameGetsSuffix() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ora-writer-tests-\(UUID().uuidString)")
        var comps = DateComponents()
        (comps.year, comps.month, comps.day, comps.hour, comps.minute) = (2026, 8, 6, 14, 32)
        let date = Calendar.current.date(from: comps)!
        let a = try MeetingTranscriptWriter(folder: dir, date: date)
        let b = try MeetingTranscriptWriter(folder: dir, date: date)
        #expect(a.fileURL != b.fileURL)
        #expect(b.fileURL.lastPathComponent == "2026-08-06 14.32 (2).md")
    }

    @Test func transcriptPlainTextForLLM() throws {
        let w = try makeWriter()
        try w.append(start: 4, end: 9, label: "You", text: "Hello.")
        try w.append(start: 10, end: 12, label: "Speaker 1", text: "Hi.")
        #expect(w.transcriptPlainText == "You: Hello.\n\nSpeaker 1: Hi.")
    }

    @Test func hmsFormatting() {
        #expect(MeetingTranscriptWriter.hms(4) == "00:00:04")
        #expect(MeetingTranscriptWriter.hms(3_725) == "01:02:05")
    }
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `xcodebuild test ... -only-testing:oraTests/MeetingTranscriptWriterTests`
Expected: FAIL — type not found.

- [ ] **Step 3: Implement `ora/MeetingTranscriptWriter.swift`**

```swift
//
//  MeetingTranscriptWriter.swift
//  ora
//
//  Crash-safe incremental markdown for meeting transcripts. The file on disk
//  is always valid: a header stub is written at start, committed segments are
//  appended (merging consecutive same-speaker segments within a 3 s gap by
//  rewriting the open tail paragraph), and finalize atomically rewrites the
//  whole file (temp + rename) with the LLM title/summary and time-sorted
//  segments.
//

import Foundation

nonisolated final class MeetingTranscriptWriter {
    struct Segment: Sendable, Equatable {
        var start: Double
        var end: Double
        var label: String
        var text: String
    }

    let fileURL: URL
    /// In-memory mirror of everything appended. Internal setter on purpose:
    /// MeetingSession rewrites "Speaker N" labels to "Them" at finalize when
    /// only one remote speaker was ever seen.
    var segments: [Segment] = []

    private let mergeGap = 3.0
    private let startedLine: String
    private let placeholderTitle: String
    private var handle: FileHandle
    /// Byte offset where the currently-open paragraph begins (for tail rewrite).
    private var openParagraphOffset: UInt64
    private var openParagraph: (start: Double, end: Double, label: String, texts: [String])?

    init(folder: URL, date: Date) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH.mm"
        let base = df.string(from: date)
        var url = folder.appendingPathComponent("\(base).md")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(base) (\(n)).md")
            n += 1
        }
        fileURL = url

        let tf = DateFormatter()
        tf.dateFormat = "yyyy-MM-dd HH:mm"
        placeholderTitle = "Meeting \(tf.string(from: date))"
        startedLine = "- Started: \(tf.string(from: date))"

        let stub = "# \(placeholderTitle)\n\(startedLine)\n\n## Transcript\n\n"
        try stub.data(using: .utf8)!.write(to: url, options: .atomic)
        handle = try FileHandle(forWritingTo: url)
        openParagraphOffset = try handle.seekToEnd()
    }

    func append(start: Double, end: Double, label: String, text: String) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        segments.append(Segment(start: start, end: end, label: label, text: trimmed))

        if var open = openParagraph, open.label == label, start - open.end <= mergeGap {
            open.texts.append(trimmed)
            open.end = end
            openParagraph = open
        } else {
            if openParagraph != nil {
                // Close the previous paragraph; the next one starts after it.
                openParagraphOffset = try handle.seekToEnd()
            }
            openParagraph = (start: start, end: end, label: label, texts: [trimmed])
        }
        try rewriteOpenParagraph()
    }

    func finalize(title: String?, summaryMarkdown: String?,
                  duration: TimeInterval, modelLine: String) throws {
        try? handle.close()
        var md = "# \(title?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? placeholderTitle)\n"
        md += "\(startedLine)\n"
        md += "- Duration: \(Self.durationText(duration))\n"
        md += "- Model: \(modelLine)\n\n"
        if let summary = summaryMarkdown?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            md += "## Summary\n\n\(summary)\n\n"
        }
        md += "## Transcript\n\n"
        md += Self.renderParagraphs(segments.sorted { $0.start < $1.start }, mergeGap: mergeGap)
        let tmp = fileURL.deletingLastPathComponent()
            .appendingPathComponent(".\(fileURL.lastPathComponent).tmp")
        try md.data(using: .utf8)!.write(to: tmp, options: .atomic)
        _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: tmp)
    }

    var transcriptPlainText: String {
        segments.sorted { $0.start < $1.start }
            .map { "\($0.label): \($0.text)" }
            .joined(separator: "\n\n")
    }

    static func hms(_ t: Double) -> String {
        let s = max(0, Int(t))
        return String(format: "%02d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
    }

    static func durationText(_ d: TimeInterval) -> String {
        let m = max(1, Int(d) / 60)
        return m >= 60 ? "\(m / 60)h \(m % 60)m" : "\(m)m"
    }

    private func rewriteOpenParagraph() throws {
        guard let open = openParagraph else { return }
        let para = "[\(Self.hms(open.start))] \(open.label): \(open.texts.joined(separator: " "))\n\n"
        try handle.seek(toOffset: openParagraphOffset)
        try handle.write(contentsOf: para.data(using: .utf8)!)
        try handle.truncate(atOffset: openParagraphOffset + UInt64(para.utf8.count))
        try handle.synchronize()
    }

    private static func renderParagraphs(_ sorted: [Segment], mergeGap: Double) -> String {
        var out: [String] = []
        var open: (start: Double, end: Double, label: String, texts: [String])?
        func close() {
            if let o = open {
                out.append("[\(hms(o.start))] \(o.label): \(o.texts.joined(separator: " "))")
            }
            open = nil
        }
        for seg in sorted {
            if var o = open, o.label == seg.label, seg.start - o.end <= mergeGap {
                o.texts.append(seg.text)
                o.end = seg.end
                open = o
            } else {
                close()
                open = (seg.start, seg.end, seg.label, [seg.text])
            }
        }
        close()
        return out.joined(separator: "\n\n") + (out.isEmpty ? "" : "\n")
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
```

- [ ] **Step 4: Run tests to verify they pass**

Run: `xcodebuild test ... -only-testing:oraTests/MeetingTranscriptWriterTests`
Expected: 9 PASS.

- [ ] **Step 5: Commit**

```bash
git add ora/MeetingTranscriptWriter.swift oraTests/MeetingTranscriptWriterTests.swift
git commit -m "MeetingTranscriptWriter: crash-safe incremental markdown with merge + atomic finalize"
```

---

### Task 6: MeetingAudioWriter — stereo WAV + m4a finalize

**Files:**
- Create: `ora/MeetingAudioWriter.swift`
- Test: `oraTests/MeetingAudioWriterTests.swift`

**Interfaces:**
- Produces:
  ```swift
  nonisolated final class MeetingAudioWriter {
      let wavURL: URL
      init(wavURL: URL, sampleRate: Double = 16_000) throws   // writes 44-byte header
      func append(mic: [Float], system: [Float])              // pads shorter side with zeros
      func flush()                                            // patch sizes + fsync (~1 s cadence)
      func finishAndEncodeM4A() throws -> URL                 // sibling .m4a; deletes wav
      func cancel()                                           // close, keep wav as-is
  }
  ```
- Consumed by: `MeetingSession` (Task 10).

- [ ] **Step 1: Write the failing tests**

`oraTests/MeetingAudioWriterTests.swift`:

```swift
//
//  MeetingAudioWriterTests.swift
//  oraTests
//

import AVFoundation
import Foundation
import Testing
@testable import ora

struct MeetingAudioWriterTests {
    private func tempWav() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ora-audio-\(UUID().uuidString).wav")
    }

    @Test func writesReadableStereoWav() throws {
        let url = tempWav()
        let w = try MeetingAudioWriter(wavURL: url)
        let mic = [Float](repeating: 0.5, count: 16_000)
        let sys = [Float](repeating: -0.5, count: 16_000)
        w.append(mic: mic, system: sys)
        w.flush()
        w.cancel()
        let file = try AVAudioFile(forReading: url)
        #expect(file.fileFormat.channelCount == 2)
        #expect(file.fileFormat.sampleRate == 16_000)
        #expect(file.length == 16_000)
        let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16)!
        try file.read(into: buf, frameCount: 16)
        // L = mic (positive), R = system (negative).
        #expect(buf.floatChannelData![0][0] > 0.4)
        #expect(buf.floatChannelData![1][0] < -0.4)
    }

    @Test func padsShorterChannelWithZeros() throws {
        let url = tempWav()
        let w = try MeetingAudioWriter(wavURL: url)
        w.append(mic: [Float](repeating: 0.5, count: 1_000), system: [])
        w.flush()
        w.cancel()
        let file = try AVAudioFile(forReading: url)
        #expect(file.length == 1_000)
    }

    @Test func encodesM4AAndDeletesWav() throws {
        let url = tempWav()
        let w = try MeetingAudioWriter(wavURL: url)
        w.append(mic: [Float](repeating: 0.2, count: 32_000),
                 system: [Float](repeating: 0.1, count: 32_000))
        w.flush()
        let m4a = try w.finishAndEncodeM4A()
        #expect(FileManager.default.fileExists(atPath: m4a.path))
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(m4a.pathExtension == "m4a")
        let encoded = try AVAudioFile(forReading: m4a)
        #expect(encoded.length > 0)
    }
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `xcodebuild test ... -only-testing:oraTests/MeetingAudioWriterTests`
Expected: FAIL — type not found.

- [ ] **Step 3: Implement `ora/MeetingAudioWriter.swift`**

```swift
//
//  MeetingAudioWriter.swift
//  ora
//
//  Rolling stereo WAV during a meeting (L = echo-gated mic, R = system audio),
//  16-bit PCM 16 kHz, header patched on every flush so a crash always leaves a
//  playable file. Finalize re-encodes to AAC (.m4a) and deletes the WAV.
//

import AVFoundation
import Foundation

nonisolated final class MeetingAudioWriter {
    let wavURL: URL
    private let sampleRate: Double
    private let handle: FileHandle
    private var dataBytes: UInt32 = 0

    init(wavURL: URL, sampleRate: Double = 16_000) throws {
        self.wavURL = wavURL
        self.sampleRate = sampleRate
        FileManager.default.createFile(atPath: wavURL.path, contents: nil)
        handle = try FileHandle(forWritingTo: wavURL)
        try handle.write(contentsOf: Self.header(sampleRate: sampleRate, dataBytes: 0))
    }

    func append(mic: [Float], system: [Float]) {
        let frames = max(mic.count, system.count)
        guard frames > 0 else { return }
        var pcm = [Int16](repeating: 0, count: frames * 2)
        for i in 0..<frames {
            let l = i < mic.count ? mic[i] : 0
            let r = i < system.count ? system[i] : 0
            pcm[i * 2] = Int16(max(-1, min(1, l)) * 32_767)
            pcm[i * 2 + 1] = Int16(max(-1, min(1, r)) * 32_767)
        }
        let data = pcm.withUnsafeBufferPointer { Data(buffer: $0) }
        try? handle.write(contentsOf: data)
        dataBytes += UInt32(data.count)
    }

    /// Patch the RIFF/data sizes and fsync. Call ~1× per second.
    func flush() {
        guard let end = try? handle.offset() else { return }
        var riffSize = UInt32(36) + dataBytes
        var dSize = dataBytes
        try? handle.seek(toOffset: 4)
        try? handle.write(contentsOf: Data(bytes: &riffSize, count: 4))
        try? handle.seek(toOffset: 40)
        try? handle.write(contentsOf: Data(bytes: &dSize, count: 4))
        try? handle.seek(toOffset: end)
        try? handle.synchronize()
    }

    func finishAndEncodeM4A() throws -> URL {
        flush()
        try handle.close()
        let m4aURL = wavURL.deletingPathExtension().appendingPathExtension("m4a")
        let source = try AVAudioFile(forReading: wavURL)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 64_000,
        ]
        let dest = try AVAudioFile(forWriting: m4aURL, settings: settings)
        let bufFrames: AVAudioFrameCount = 32_768
        let buf = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: bufFrames)!
        while source.framePosition < source.length {
            try source.read(into: buf, frameCount: bufFrames)
            if buf.frameLength == 0 { break }
            try dest.write(from: buf)
        }
        try FileManager.default.removeItem(at: wavURL)
        return m4aURL
    }

    func cancel() {
        flush()
        try? handle.close()
    }

    private static func header(sampleRate: Double, dataBytes: UInt32) -> Data {
        let sr = UInt32(sampleRate)
        var d = Data()
        d.append(contentsOf: Array("RIFF".utf8))
        d.append(uint32: 36 + dataBytes)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8))
        d.append(uint32: 16)                       // fmt chunk size
        d.append(uint16: 1)                        // PCM
        d.append(uint16: 2)                        // stereo
        d.append(uint32: sr)
        d.append(uint32: sr * 4)                   // byte rate: sr × 2 ch × 2 bytes
        d.append(uint16: 4)                        // block align
        d.append(uint16: 16)                       // bits per sample
        d.append(contentsOf: Array("data".utf8))
        d.append(uint32: dataBytes)
        return d
    }
}

private extension Data {
    mutating func append(uint32 v: UInt32) { var x = v.littleEndian; append(Data(bytes: &x, count: 4)) }
    mutating func append(uint16 v: UInt16) { var x = v.littleEndian; append(Data(bytes: &x, count: 2)) }
}
```

- [ ] **Step 4: Run tests to verify they pass**

Run: `xcodebuild test ... -only-testing:oraTests/MeetingAudioWriterTests`
Expected: 3 PASS.

- [ ] **Step 5: Commit**

```bash
git add ora/MeetingAudioWriter.swift oraTests/MeetingAudioWriterTests.swift
git commit -m "MeetingAudioWriter: rolling stereo WAV with m4a finalize"
```

---

### Task 7: STTWorker.transcribeAligned, MicRecorder.drainSamples, DiarizationWorker

**Files:**
- Modify: `ora/STTWorker.swift`
- Modify: `ora/MicRecorder.swift` (add one method after `snapshotSamples()`, ~line 70)
- Create: `ora/DiarizationWorker.swift`

**Interfaces:**
- Consumes: `SpeakerSpan` (Task 4).
- Produces:
  - `struct AlignedSentence: Sendable, Equatable { var text: String; var start: Double; var end: Double }` (times relative to the chunk start, seconds)
  - `STTWorker.transcribeAligned(_ samples: [Float]) -> [AlignedSentence]?` (nil = model not loaded)
  - `MicRecorder.drainSamples() -> [Float]` (returns accumulated samples and clears the buffer)
  - `actor DiarizationWorker { var isLoaded: Bool; func load() async throws; func feed(_ samples: [Float]) async -> [SpeakerSpan]; func allSpans() -> [SpeakerSpan]; func reset() }` — `feed` consumes 16 kHz mono system audio in arrival order and returns all spans so far (global meeting clock). Failures are swallowed and logged; spans just stop growing.

- [ ] **Step 1: Add `AlignedSentence` + `transcribeAligned` to `ora/STTWorker.swift`**

Parakeet's `STTOutput.segments` is `[[String: Any]]` with keys `"text"` (String), `"start"` (Double), `"end"` (Double) — verified against `ParakeetAlignedResult.segments` in the package source. Add below the existing `transcribe`:

```swift
nonisolated struct AlignedSentence: Sendable, Equatable {
    var text: String
    var start: Double
    var end: Double
}

// inside actor STTWorker:

    /// Sentence-level transcription with timestamps (relative to the chunk
    /// start). Same serialization guarantees as `transcribe`. Returns nil if
    /// the model isn't loaded, [] if no speech was recognized.
    func transcribeAligned(_ samples: [Float]) -> [AlignedSentence]? {
        guard let model else { return nil }
        let output = model.generate(audio: MLXArray(samples))
        let duration = Double(samples.count) / 16_000
        let sentences = (output.segments ?? []).compactMap { dict -> AlignedSentence? in
            guard let text = (dict["text"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty,
                  let start = dict["start"] as? Double,
                  let end = dict["end"] as? Double else { return nil }
            return AlignedSentence(text: text, start: start, end: end)
        }
        if sentences.isEmpty {
            let text = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? [] : [AlignedSentence(text: text, start: 0, end: duration)]
        }
        return sentences
    }
```

- [ ] **Step 2: Add `drainSamples` to `ora/MicRecorder.swift`**

After `snapshotSamples()` (~line 70):

```swift
    /// Returns the samples accumulated since the last drain and clears the
    /// buffer. Used by the meeting drive loop so a long recording doesn't
    /// grow the array unboundedly. Push-to-talk uses snapshot/stop instead.
    func drainSamples() -> [Float] {
        lock.lock(); defer { lock.unlock() }
        let copy = samples
        samples.removeAll(keepingCapacity: true)
        return copy
    }
```

- [ ] **Step 3: Create `ora/DiarizationWorker.swift`**

```swift
//
//  DiarizationWorker.swift
//  ora
//
//  STTWorker's sibling: owns the streaming Sortformer diarization model and
//  is its sole caller, so Metal work is serialized and the streaming state
//  (arrival-order speaker cache) is never touched concurrently. Best-effort
//  by design — any failure just stops spans from growing; MeetingSession
//  falls back to plain "Them" labels.
//

import Foundation
import MLX
import MLXAudioVAD
import os

actor DiarizationWorker {
    static let modelId = "mlx-community/diar_streaming_sortformer_4spk-v2.1-fp16"

    private let log = Logger(subsystem: "studio.oio.ora", category: "Diarization")
    private var model: SortformerModel?
    private var state: StreamingState?
    private var spans: [SpeakerSpan] = []

    var isLoaded: Bool { model != nil }

    /// Downloads weights (~250 MB) on first call. Safe to call repeatedly.
    func load() async throws {
        guard model == nil else { return }
        let m = try await SortformerModel.fromPretrained(Self.modelId)
        model = m
        state = m.initStreamingState()
    }

    /// Feed the next block of 16 kHz mono system audio (arrival order matters —
    /// the streaming state assumes contiguity). Returns all spans so far on the
    /// global meeting clock.
    func feed(_ samples: [Float]) async -> [SpeakerSpan] {
        guard let model, let state, !samples.isEmpty else { return spans }
        do {
            let (output, newState) = try await model.feed(chunk: MLXArray(samples), state: state)
            self.state = newState
            merge(output.segments.map {
                SpeakerSpan(start: Double($0.start), end: Double($0.end), speaker: $0.speaker)
            })
        } catch {
            log.error("Sortformer feed failed: \(error.localizedDescription, privacy: .public)")
        }
        return spans
    }

    func allSpans() -> [SpeakerSpan] { spans }

    func reset() {
        state = model?.initStreamingState()
        spans = []
    }

    /// Coalesce adjacent same-speaker spans (gap < 0.25 s) so the list stays
    /// small over a long meeting.
    private func merge(_ new: [SpeakerSpan]) {
        for span in new {
            if var last = spans.last, last.speaker == span.speaker,
               span.start - last.end < 0.25 {
                last.end = max(last.end, span.end)
                spans[spans.count - 1] = last
            } else {
                spans.append(span)
            }
        }
    }
}
```

**Verify at implementation time:** `feed`'s returned segments must already be offset by the state's `framesProcessed` (the package computes `chunkTimeOffset` internally — confirm by checking `predsToSegments`'s call site in `Sortformer.swift` around line 800, in the SPM checkout under `build/SourcePackages/checkouts/mlx-audio-swift`). If segments come back chunk-relative, add the offset here: track `fedSamples`, add `Double(fedSamples) / 16_000` to each span before merging.

- [ ] **Step 4: Compile check**

Run the compile command from Global Constraints. Expected: BUILD SUCCEEDED. (No unit tests — these are thin model-bound wrappers; behavior is covered by the manual test batch.)

- [ ] **Step 5: Commit**

```bash
git add ora/STTWorker.swift ora/MicRecorder.swift ora/DiarizationWorker.swift
git commit -m "Aligned transcription, mic drain, and Sortformer diarization worker"
```

---

### Task 8: SystemAudioTap — CoreAudio process tap capture

**Files:**
- Create: `ora/SystemAudioTap.swift`
- Modify: `ora/AudioDevices.swift` (filter the tap aggregate out of the input list)

**Interfaces:**
- Produces: `nonisolated final class SystemAudioTap: @unchecked Sendable { static let aggregateName = "ora-audio-tap"; func start() throws; func stop(); func drain() -> [Float]; var currentPeak: Float; var needsRestart: Bool (consumed via consumeRestartFlag()) }` — 16 kHz mono Float output, same contract as `MicRecorder`.
- Consumed by: `MeetingSession` (Task 10).

- [ ] **Step 1: Implement `ora/SystemAudioTap.swift`**

```swift
//
//  SystemAudioTap.swift
//  ora
//
//  Captures system audio output (the other meeting participants) via a
//  CoreAudio process tap + private aggregate device — the AudioCap technique,
//  same as anarlog. NOT ScreenCaptureKit: lower latency, no video pipeline,
//  no screen-recording entitlement. Requires the "System Audio Recording
//  Only" TCC grant (NSAudioCaptureUsageDescription); the OS prompts on first
//  tap creation — there is no request API.
//
//  The tap's sample rate follows the user's OUTPUT device, so a default-
//  output change sets `needsRestart`; the meeting drive loop tears the tap
//  down and rebuilds it (hot-swapping a converter mid-IOProc is not worth
//  the complexity).
//

import AVFoundation
import CoreAudio
import Foundation
import os

nonisolated final class SystemAudioTap: @unchecked Sendable {
    /// Also filtered out of the input-device picker (AudioDevices.listInputs):
    /// private aggregates still enumerate inside their owning process, and we
    /// must never let the tap be selected as a microphone.
    static let aggregateName = "ora-audio-tap"

    private let log = Logger(subsystem: "studio.oio.ora", category: "SystemTap")
    private let lock = NSLock()
    private var samples: [Float] = []
    private var _peak: Float = 0
    private var _needsRestart = false

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var outputListenerInstalled = false
    private let queue = DispatchQueue(label: "studio.oio.ora.audio.tap", qos: .userInteractive)

    // Touched only on `queue`.
    private var converter: AVAudioConverter?
    private var tapFormat: AVAudioFormat?
    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    var currentPeak: Float {
        lock.lock(); defer { lock.unlock() }
        return _peak
    }

    func drain() -> [Float] {
        lock.lock(); defer { lock.unlock() }
        let copy = samples
        samples.removeAll(keepingCapacity: true)
        return copy
    }

    /// True once after the default output device changed; caller stop()s and
    /// start()s the tap.
    func consumeRestartFlag() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let v = _needsRestart
        _needsRestart = false
        return v
    }

    func start() throws {
        stop()
        lock.lock(); samples.removeAll(); _peak = 0; lock.unlock()

        let desc = CATapDescription(monoGlobalTapButExcludeProcesses: [])
        desc.name = Self.aggregateName
        desc.isPrivate = true

        var tap = AudioObjectID(kAudioObjectUnknown)
        var err = AudioHardwareCreateProcessTap(desc, &tap)
        guard err == noErr else {
            throw NSError(domain: "SystemAudioTap", code: Int(err), userInfo: [
                NSLocalizedDescriptionKey: "System-audio tap creation failed (\(err)) — check System Settings → Privacy & Security → Screen & System Audio Recording."])
        }
        tapID = tap

        // The tap's ASBD tells us the true source format (rate follows the
        // user's output device; mono because the tap is a mono mixdown).
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        err = AudioObjectGetPropertyData(tap, &addr, 0, nil, &size, &asbd)
        guard err == noErr, let inFormat = AVAudioFormat(streamDescription: &asbd) else {
            stop()
            throw NSError(domain: "SystemAudioTap", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Could not read tap format (\(err))."])
        }
        queue.sync {
            tapFormat = inFormat
            converter = AVAudioConverter(from: inFormat, to: targetFormat)
        }
        log.info("Tap format: \(inFormat.sampleRate, privacy: .public) Hz, \(inFormat.channelCount, privacy: .public) ch → 16 kHz mono")

        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey as String: Self.aggregateName,
            kAudioAggregateDeviceUIDKey as String: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey as String: true,
            kAudioAggregateDeviceTapAutoStartKey as String: true,
            kAudioAggregateDeviceTapListKey as String: [
                [kAudioSubTapUIDKey as String: desc.uuid.uuidString]
            ],
        ]
        var agg = AudioObjectID(kAudioObjectUnknown)
        err = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &agg)
        guard err == noErr else {
            stop()
            throw NSError(domain: "SystemAudioTap", code: Int(err),
                          userInfo: [NSLocalizedDescriptionKey: "Aggregate device creation failed (\(err))."])
        }
        aggregateID = agg

        err = AudioDeviceCreateIOProcIDWithBlock(&procID, agg, queue) { [weak self] _, inInputData, _, _, _ in
            self?.handleInput(inInputData)
        }
        guard err == noErr, procID != nil else {
            stop()
            throw NSError(domain: "SystemAudioTap", code: Int(err),
                          userInfo: [NSLocalizedDescriptionKey: "IOProc creation failed (\(err))."])
        }
        err = AudioDeviceStart(agg, procID)
        guard err == noErr else {
            stop()
            throw NSError(domain: "SystemAudioTap", code: Int(err),
                          userInfo: [NSLocalizedDescriptionKey: "AudioDeviceStart failed (\(err))."])
        }
        installOutputListenerIfNeeded()
    }

    func stop() {
        if aggregateID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggregateID, procID)
                AudioDeviceDestroyIOProcID(aggregateID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
            procID = nil
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        queue.sync {
            converter = nil
            tapFormat = nil
        }
    }

    // Runs on `queue` (the IOProc's dispatch queue).
    private func handleInput(_ ablPtr: UnsafePointer<AudioBufferList>) {
        guard let inFormat = tapFormat, let converter else { return }
        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: ablPtr))
        guard let buffer = abl.first, let data = buffer.mData else { return }
        let bytesPerFrame = Int(inFormat.streamDescription.pointee.mBytesPerFrame)
        guard bytesPerFrame > 0 else { return }
        let frames = AVAudioFrameCount(Int(buffer.mDataByteSize) / bytesPerFrame)
        guard frames > 0,
              let inBuffer = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: frames) else { return }
        inBuffer.frameLength = frames
        memcpy(inBuffer.audioBufferList.pointee.mBuffers.mData, data, Int(buffer.mDataByteSize))

        let ratio = targetFormat.sampleRate / inFormat.sampleRate
        let outCapacity = AVAudioFrameCount(Double(frames) * ratio + 1_024)
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else { return }
        var delivered = false
        // .noDataNow (not .endOfStream) — same resampler-continuity rule as
        // MicRecorder; flushing per callback scrambles the audio.
        let status = converter.convert(to: outBuffer, error: nil) { _, statusPtr in
            if delivered { statusPtr.pointee = .noDataNow; return nil }
            delivered = true
            statusPtr.pointee = .haveData
            return inBuffer
        }
        guard status != .error, let channel = outBuffer.floatChannelData else { return }
        let chunk = Array(UnsafeBufferPointer(start: channel[0], count: Int(outBuffer.frameLength)))
        guard !chunk.isEmpty else { return }
        var peak: Float = 0
        for s in chunk { let a = abs(s); if a > peak { peak = a } }
        lock.lock()
        samples.append(contentsOf: chunk)
        _peak = peak
        lock.unlock()
    }

    private func installOutputListenerIfNeeded() {
        guard !outputListenerInstalled else { return }
        outputListenerInstalled = true
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &addr, queue
        ) { [weak self] _, _ in
            guard let self else { return }
            self.lock.lock()
            self._needsRestart = true
            self.lock.unlock()
            self.log.info("Default output device changed — tap restart requested")
        }
    }
}
```

- [ ] **Step 2: Filter the tap out of the input-device picker**

In `ora/AudioDevices.swift`, find `listInputs` and exclude any device whose name equals `SystemAudioTap.aggregateName` (match on the name the HAL reports; also skip UIDs we created if simpler). Example — adapt to the function's actual shape:

```swift
// inside listInputs, when assembling the result array:
.filter { $0.name != SystemAudioTap.aggregateName }
```

- [ ] **Step 3: Compile check**

Run the compile command. Expected: BUILD SUCCEEDED. Likely friction points: `CATapDescription` initializer label (`CATapDescription(monoGlobalTapButExcludeProcesses: [])`) and the aggregate-dictionary key constants (`kAudioSubTapUIDKey` exists on macOS 14.4+; if unavailable under that name, use the literal `"taps"` list key / `"uid"` subkey per `AudioHardware.h`).

- [ ] **Step 4: Commit**

```bash
git add ora/SystemAudioTap.swift ora/AudioDevices.swift
git commit -m "SystemAudioTap: CoreAudio process-tap capture of system audio"
```

---

### Task 9: PromptTemplate.meetingSummary + title parsing

**Files:**
- Modify: `ora/PromptTemplate.swift`
- Test: `oraTests/PromptTemplateTests.swift` (append a new suite)

**Interfaces:**
- Produces:
  - `PromptTemplate.meetingSummary(transcript: String) -> (system: String, user: String)`
  - `PromptTemplate.splitTitledSummary(_ response: String) -> (title: String?, body: String)` — parses the LLM's `# Title` first line.
- Consumed by: `MeetingSession.finalize` (Task 10).

- [ ] **Step 1: Write the failing tests** (append to `oraTests/PromptTemplateTests.swift`)

```swift
struct MeetingSummaryPromptTests {
    @Test func promptEmbedsTranscriptAndDemandsTitle() {
        let p = PromptTemplate.meetingSummary(transcript: "You: Hello.\n\nSpeaker 1: Hi.")
        #expect(p.user.contains("You: Hello."))
        #expect(p.system.contains("# "))          // instructs a first-line title
        #expect(p.system.lowercased().contains("markdown"))
    }

    @Test func splitParsesTitleAndBody() {
        let r = PromptTemplate.splitTitledSummary("# Weekly sync\n\n### Key points\n- a")
        #expect(r.title == "Weekly sync")
        #expect(r.body == "### Key points\n- a")
    }

    @Test func splitWithoutTitleReturnsNilTitle() {
        let r = PromptTemplate.splitTitledSummary("### Key points\n- a")
        #expect(r.title == nil)
        #expect(r.body == "### Key points\n- a")
    }

    @Test func splitTolleratesLeadingWhitespace() {
        let r = PromptTemplate.splitTitledSummary("\n  # T\nbody")
        #expect(r.title == "T")
        #expect(r.body == "body")
    }
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `xcodebuild test ... -only-testing:oraTests/MeetingSummaryPromptTests`
Expected: FAIL — members not found.

- [ ] **Step 3: Implement in `ora/PromptTemplate.swift`** (follow the file's existing style; add at the end of the type)

```swift
    /// Meeting-summary prompt (modeled on anarlog's enhance prompt). The
    /// response's first line must be "# <title>"; splitTitledSummary parses it.
    static func meetingSummary(transcript: String) -> (system: String, user: String) {
        let system = """
        You are an expert at writing structured meeting summaries. You will \
        receive a meeting transcript with speaker labels.

        Output rules:
        - Respond with markdown only. No code fences, no preamble, no epilogue.
        - The FIRST line must be a level-1 heading with a short, specific \
        meeting title (5 words or fewer): `# <title>`.
        - Then sections as level-3 headings, in this order, each with concise \
        bullet points: `### Key points`, `### Decisions`, `### Action items`.
        - Omit a section entirely if the meeting had none of it.
        - Be specific; use names/labels from the transcript. Never invent \
        content that is not in the transcript.
        """
        let user = "# Transcript\n\n\(transcript)"
        return (system, user)
    }

    /// Splits an LLM response whose first non-empty line may be "# Title".
    static func splitTitledSummary(_ response: String) -> (title: String?, body: String) {
        let trimmed = response.trimmingCharacters(in: .whitespacesAndNewlines)
        var lines = trimmed.components(separatedBy: "\n")
        guard let first = lines.first?.trimmingCharacters(in: .whitespaces),
              first.hasPrefix("# ") else {
            return (nil, trimmed)
        }
        lines.removeFirst()
        let body = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return (String(first.dropFirst(2)).trimmingCharacters(in: .whitespaces), body)
    }
```

- [ ] **Step 4: Run tests to verify they pass**

Run: `xcodebuild test ... -only-testing:oraTests/MeetingSummaryPromptTests`
Expected: 4 PASS.

- [ ] **Step 5: Commit**

```bash
git add ora/PromptTemplate.swift oraTests/PromptTemplateTests.swift
git commit -m "PromptTemplate: meeting summary prompt with first-line title contract"
```

---

### Task 10: MeetingSession — the orchestrator

**Files:**
- Create: `ora/MeetingSession.swift`
- Modify: `ora/Pipeline.swift` (own a lazy `meeting`, ~line 48 next to `midi`)

**Interfaces:**
- Consumes: everything from Tasks 2–9 (`SpeechChunker`, `SpeechChunk`, `EchoGate`, `SpeakerSpan`, `SpeakerMapper`, `MeetingTranscriptWriter`, `MeetingAudioWriter`, `AlignedSentence`, `STTWorker.transcribeAligned`, `MicRecorder.drainSamples`, `DiarizationWorker`, `SystemAudioTap`, `PromptTemplate.meetingSummary/splitTitledSummary`), plus existing `LLMChat`, `VocabStore`, `TranscriptPostProcessor`, `HUD`.
- Produces (used by Tasks 11):
  - `MeetingSession.State` enum (`idle`, `recording(started: Date)`, `finalizing`), `state`, `isActive: Bool`, `elapsed: TimeInterval`
  - `func start() async`, `func stop() async`
  - Settings surface: `var folderPath: String`, `var keepAudio: Bool`, `var generateSummary: Bool` (UserDefaults-backed)
  - `var onStateChange: (() -> Void)?` (AppDelegate hooks the status-item icon)
  - `Pipeline.meeting: MeetingSession`

- [ ] **Step 1: Create `ora/MeetingSession.swift`**

```swift
//
//  MeetingSession.swift
//  ora
//
//  Long-running meeting mode next to push-to-talk. Owns its own mic capture
//  (second AVCaptureSession — F9/F10 stay usable), the system-audio tap, the
//  per-channel chunkers, and the markdown/audio writers. A ~250 ms drive
//  loop moves audio; STT chunks are dispatched on a serialized task chain
//  through the shared STTWorker; system audio additionally feeds the
//  Sortformer diarization worker. Mic = "You"; system channel is labeled by
//  diarization ("Speaker N"), collapsing to "Them" if only one remote
//  speaker was ever seen.
//

import AppKit
import Foundation
import Observation
import os

@MainActor
@Observable
final class MeetingSession {
    enum State: Equatable {
        case idle
        case recording(started: Date)
        case finalizing
    }

    private enum Channel { case mic, system }

    private let log = Logger(subsystem: "studio.oio.ora", category: "Meeting")

    private(set) var state: State = .idle
    var isActive: Bool { state != .idle }
    var elapsed: TimeInterval {
        if case .recording(let started) = state { return Date().timeIntervalSince(started) }
        return 0
    }
    /// AppDelegate hooks this to swap the status-item icon.
    @ObservationIgnored var onStateChange: (() -> Void)?

    // MARK: Settings (UserDefaults-backed)

    private static let folderKey = "meetingsFolder"
    private static let keepAudioKey = "meetingKeepAudio"
    private static let summaryKey = "meetingGenerateSummary"

    var folderPath: String = UserDefaults.standard.string(forKey: MeetingSession.folderKey)
        ?? ("~/Documents/ora-meetings" as NSString).expandingTildeInPath {
        didSet { UserDefaults.standard.set(folderPath, forKey: Self.folderKey) }
    }
    var keepAudio: Bool = (UserDefaults.standard.object(forKey: MeetingSession.keepAudioKey) as? Bool) ?? true {
        didSet { UserDefaults.standard.set(keepAudio, forKey: Self.keepAudioKey) }
    }
    var generateSummary: Bool = (UserDefaults.standard.object(forKey: MeetingSession.summaryKey) as? Bool) ?? true {
        didSet { UserDefaults.standard.set(generateSummary, forKey: Self.summaryKey) }
    }

    // MARK: Collaborators

    private let stt: STTWorker
    private let llm: LLMChat
    private let vocab: VocabStore
    private let sttReady: () -> Bool
    private let pipelineIdle: () -> Bool
    private let restoreSystemPrompt: () -> Void
    let diarization = DiarizationWorker()

    private let mic = MicRecorder()
    private let tap = SystemAudioTap()
    private var micChunker = SpeechChunker()
    private var sysChunker = SpeechChunker()
    private var echoGate = EchoGate()
    private var transcript: MeetingTranscriptWriter?
    private var audio: MeetingAudioWriter?

    private var driveTask: Task<Void, Never>?
    private var sttChain: Task<Void, Never>?
    private var diarPending: [Float] = []
    private var lastRemoteSpeaker: Int?
    private var remoteSpeakersSeen: Set<Int> = []
    private var lastCommittedLine = ""
    private var micLive = false
    private var tapLive = false
    private var ticksSinceFlush = 0

    init(stt: STTWorker, llm: LLMChat, vocab: VocabStore,
         sttReady: @escaping () -> Bool,
         pipelineIdle: @escaping () -> Bool,
         restoreSystemPrompt: @escaping () -> Void) {
        self.stt = stt
        self.llm = llm
        self.vocab = vocab
        self.sttReady = sttReady
        self.pipelineIdle = pipelineIdle
        self.restoreSystemPrompt = restoreSystemPrompt
    }

    // MARK: Lifecycle

    func start() async {
        guard state == .idle else { return }
        guard sttReady() else {
            HUD.shared.show("loading model… try again shortly")
            return
        }

        // Diarization is best-effort; a failed load degrades labels to "Them".
        if !(await diarization.isLoaded) {
            HUD.shared.show("loading diarization model…", autoHide: false)
            do { try await diarization.load() } catch {
                log.error("Diarization load failed: \(error.localizedDescription, privacy: .public)")
                HUD.shared.show("diarization unavailable — using You/Them")
            }
        }
        await diarization.reset()

        let folder = URL(fileURLWithPath: folderPath, isDirectory: true)
        let now = Date()
        do {
            transcript = try MeetingTranscriptWriter(folder: folder, date: now)
        } catch {
            HUD.shared.show("meeting: cannot write to \(folder.lastPathComponent)")
            log.error("Transcript writer failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        let wavURL = transcript!.fileURL.deletingPathExtension().appendingPathExtension("wav")
        audio = try? MeetingAudioWriter(wavURL: wavURL)

        micLive = false
        tapLive = false
        if await mic.requestPermissionIfNeeded() {
            do { try mic.start(pinnedUID: nil); micLive = true } catch {
                log.error("Meeting mic failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        do { try tap.start(); tapLive = true } catch {
            log.error("System tap failed: \(error.localizedDescription, privacy: .public)")
        }
        guard micLive || tapLive else {
            HUD.shared.show("meeting: no audio source available")
            transcript = nil
            audio?.cancel()
            audio = nil
            return
        }
        if !tapLive {
            HUD.shared.show("system audio unavailable — recording mic only")
            // Spec: give the user a path to the buried toggle (macOS files
            // "System Audio Recording Only" under Screen & System Audio Recording).
            NSWorkspace.shared.open(URL(string:
                "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
        } else if !micLive {
            HUD.shared.show("mic unavailable — recording system audio only")
        }

        micChunker = SpeechChunker()
        sysChunker = SpeechChunker()
        echoGate = EchoGate()
        diarPending = []
        lastRemoteSpeaker = nil
        remoteSpeakersSeen = []
        lastCommittedLine = ""
        state = .recording(started: now)
        onStateChange?()

        driveTask = Task { [weak self] in
            while let self, !Task.isCancelled, case .recording = self.state {
                try? await Task.sleep(nanoseconds: 250_000_000)
                await self.tick()
            }
        }
    }

    func stop() async {
        guard case .recording = state else { return }
        state = .finalizing
        onStateChange?()
        HUD.shared.show("finalizing meeting…", autoHide: false)

        driveTask?.cancel()
        driveTask = nil

        // Final drain + flush of both channels.
        let micTail = micLive ? mic.stop() : []
        tap.stop()
        let sysTail = tap.drain()
        let gatedTail = echoGate.process(mic: micTail, speaker: sysTail)
        audio?.append(mic: gatedTail, system: sysTail)
        var chunks: [(SpeechChunk, Channel)] = []
        chunks += micChunker.append(gatedTail).map { ($0, Channel.mic) }
        chunks += sysChunker.append(sysTail).map { ($0, Channel.system) }
        if let tail = micChunker.flush() { chunks.append((tail, .mic)) }
        if let tail = sysChunker.flush() { chunks.append((tail, .system)) }
        diarPending.append(contentsOf: sysTail)
        let diarTail = diarPending
        diarPending = []
        _ = await diarization.feed(diarTail)
        for (chunk, channel) in chunks { dispatch(chunk: chunk, channel: channel) }

        await sttChain?.value
        sttChain = nil

        await finalize()
        state = .idle
        onStateChange?()
    }

    // MARK: Drive loop

    private func tick() async {
        guard case .recording(let started) = state else { return }

        if tapLive, tap.consumeRestartFlag() {
            tap.stop()
            do { try tap.start() } catch {
                tapLive = false
                log.error("Tap restart failed: \(error.localizedDescription, privacy: .public)")
            }
        }

        let micBlock = micLive ? mic.drainSamples() : []
        let sysBlock = tapLive ? tap.drain() : []
        let gated = echoGate.process(mic: micBlock, speaker: sysBlock)

        audio?.append(mic: gated, system: sysBlock)
        ticksSinceFlush += 1
        if ticksSinceFlush >= 4 {
            audio?.flush()
            ticksSinceFlush = 0
        }

        for chunk in micChunker.append(gated) { dispatch(chunk: chunk, channel: .mic) }
        for chunk in sysChunker.append(sysBlock) { dispatch(chunk: chunk, channel: .system) }

        diarPending.append(contentsOf: sysBlock)
        if diarPending.count >= 5 * 16_000 {
            let block = diarPending
            diarPending = []
            _ = await diarization.feed(block)   // awaited: keeps feeds ordered
        }

        // Reassert the meeting HUD unless push-to-talk currently owns it.
        if pipelineIdle() {
            let mic = self.mic
            let tap = self.tap
            HUD.shared.show("● meeting \(Self.clock(Date().timeIntervalSince(started)))",
                            level: { max(mic.currentPeak, tap.currentPeak) },
                            preview: lastCommittedLine.isEmpty ? nil : String(lastCommittedLine.suffix(120)),
                            autoHide: false)
        }
    }

    /// Serialized STT: chunks are chained so transcription order (and writer
    /// append order) matches dispatch order across both channels.
    private func dispatch(chunk: SpeechChunk, channel: Channel) {
        sttChain = Task { [previous = sttChain] in
            await previous?.value
            await self.transcribe(chunk: chunk, channel: channel)
        }
    }

    private func transcribe(chunk: SpeechChunk, channel: Channel) async {
        guard let sentences = await stt.transcribeAligned(chunk.samples), !sentences.isEmpty else { return }
        let offset = Double(chunk.startSample) / 16_000
        let spans = await diarization.allSpans()
        for s in sentences {
            let text = TranscriptPostProcessor
                .applyingVocabulary(s.text, rules: vocab.rules)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let start = offset + s.start
            let end = offset + s.end
            let label: String
            switch channel {
            case .mic:
                label = "You"
            case .system:
                let speaker = SpeakerMapper.speaker(forStart: start, end: end,
                                                    in: spans, previous: lastRemoteSpeaker)
                lastRemoteSpeaker = speaker
                if let speaker {
                    remoteSpeakersSeen.insert(speaker)
                    label = "Speaker \(speaker + 1)"
                } else {
                    label = "Them"
                }
            }
            do {
                try transcript?.append(start: start, end: end, label: label, text: text)
                lastCommittedLine = "\(label): \(text)"
            } catch {
                log.error("Transcript append failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: Finalize

    private func finalize() async {
        guard let transcript else { return }
        defer { self.transcript = nil }

        // Single remote speaker the whole meeting → simpler "Them" label.
        if remoteSpeakersSeen.count <= 1 {
            for i in transcript.segments.indices where transcript.segments[i].label.hasPrefix("Speaker ") {
                transcript.segments[i].label = "Them"
            }
        }

        var title: String?
        var summary: String?
        if generateSummary, !transcript.segments.isEmpty {
            HUD.shared.show("summarizing meeting…", autoHide: false)
            let prompt = PromptTemplate.meetingSummary(transcript: transcript.transcriptPlainText)
            llm.systemPrompt = prompt.system
            do {
                if !llm.isReady { try await llm.load() }
                var response = ""
                await llm.stream(prompt: prompt.user) { response += $0 }
                if case .failed(let msg) = llm.state {
                    log.error("Summary failed: \(msg, privacy: .public)")
                } else {
                    let parsed = PromptTemplate.splitTitledSummary(response)
                    title = parsed.title
                    summary = parsed.body.isEmpty ? nil : parsed.body
                }
            } catch {
                log.error("Summary failed: \(error.localizedDescription, privacy: .public)")
            }
            restoreSystemPrompt()
        }

        let duration: TimeInterval
        if let first = transcript.segments.first, let last = transcript.segments.last {
            duration = max(60, last.end - first.start)
        } else {
            duration = 60
        }
        let modelLine = "parakeet-tdt-0.6b-v3 · sortformer-4spk-v2.1"
        do {
            try transcript.finalize(title: title, summaryMarkdown: summary,
                                    duration: duration, modelLine: modelLine)
        } catch {
            log.error("Finalize failed: \(error.localizedDescription, privacy: .public)")
        }

        if let audio {
            if keepAudio {
                do { _ = try audio.finishAndEncodeM4A() } catch {
                    log.error("m4a encode failed (keeping wav): \(error.localizedDescription, privacy: .public)")
                    audio.cancel()
                }
            } else {
                audio.cancel()
                try? FileManager.default.removeItem(at: audio.wavURL)
            }
        }
        audio = nil

        HUD.shared.show("meeting saved → \(transcript.fileURL.lastPathComponent)")
        NSWorkspace.shared.activateFileViewerSelecting([transcript.fileURL])
    }

    private static func clock(_ t: TimeInterval) -> String {
        let s = Int(t)
        return s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
            : String(format: "%02d:%02d", s / 60, s % 60)
    }
}
```

Adjustments the implementer must make against real signatures:
- `MeetingTranscriptWriter.segments` needs `private(set) var` with settable elements for the label rewrite — change `segments` to `var segments: [Segment]` with `internal` setter (and keep the Task 5 tests passing).
- `HUD.shared.show(_:badge:level:preview:autoHide:)` — match the real parameter list in `HUD.swift` (badge omitted here).
- `llm.stream(prompt:)`'s exact signature is in `LLMChat.swift` (`Pipeline.runLLMAndPaste` shows the calling convention, including the `llm.state` failure check).
- If `NSWorkspace.activateFileViewerSelecting` feels too intrusive on every meeting, drop it — HUD line suffices (implementer's call; keep behavior consistent with HUD copy).

- [ ] **Step 2: Own it from `Pipeline`**

In `ora/Pipeline.swift`, after the `midi` property (~line 48):

```swift
    @ObservationIgnored
    private(set) lazy var meeting = MeetingSession(
        stt: stt, llm: llm, vocab: vocab,
        sttReady: { [unowned self] in sttLoaded },
        pipelineIdle: { [unowned self] in isIdleForNewPress() },
        restoreSystemPrompt: { [unowned self] in syncSystemPrompt() }
    )
```

- [ ] **Step 3: Compile check + full test suite**

Run the compile command, then the full test suite. Expected: BUILD SUCCEEDED, all existing + new tests PASS.

- [ ] **Step 4: Commit**

```bash
git add ora/MeetingSession.swift ora/Pipeline.swift ora/MeetingTranscriptWriter.swift
git commit -m "MeetingSession: dual-channel meeting orchestrator with live commits"
```

---

### Task 11: UI — menu items, status icon, Settings section

**Files:**
- Modify: `ora/AppDelegate.swift` (menu construction + `menuNeedsUpdate`)
- Modify: `ora/ContentView.swift` (new "Meetings" section)

**Interfaces:**
- Consumes: `Pipeline.meeting` (`state`, `isActive`, `elapsed`, `start()`, `stop()`, `folderPath`, `keepAudio`, `generateSummary`, `onStateChange`).

- [ ] **Step 1: Menu items in `ora/AppDelegate.swift`**

Follow the existing menu-construction style. Add one item between the hotkey reminders/Context submenu and "Cancel current run":

```swift
    private let meetingItem = NSMenuItem(title: "Start Meeting Recording",
                                         action: #selector(toggleMeeting), keyEquivalent: "")
```

Insert it into the menu where built, set `meetingItem.target = self`, and add:

```swift
    @objc private func toggleMeeting() {
        let meeting = pipeline.meeting
        Task {
            if meeting.isActive { await meeting.stop() } else { await meeting.start() }
        }
    }
```

In `menuNeedsUpdate` (top-level menu branch), refresh the title each time the menu opens:

```swift
        switch pipeline.meeting.state {
        case .idle:
            meetingItem.title = "Start Meeting Recording"
        case .recording:
            let s = Int(pipeline.meeting.elapsed)
            meetingItem.title = String(format: "Stop Meeting (%02d:%02d)", s / 60, s % 60)
        case .finalizing:
            meetingItem.title = "Finalizing Meeting…"
        }
        meetingItem.isEnabled = pipeline.meeting.state != .finalizing
```

- [ ] **Step 2: Status-icon swap**

Where the `NSStatusItem` button image is set at launch, extract a helper and hook `onStateChange`:

```swift
    private func refreshStatusIcon() {
        let name = pipeline.meeting.isActive ? "record.circle" : "smallcircle.filled.circle.fill"
        statusItem.button?.image = NSImage(systemSymbolName: name, accessibilityDescription: "ora")
    }
    // in applicationDidFinishLaunching, after creating pipeline + statusItem:
    pipeline.meeting.onStateChange = { [weak self] in self?.refreshStatusIcon() }
```

- [ ] **Step 3: Settings section in `ora/ContentView.swift`**

Add a "Meetings" section following the file's existing SwiftUI section style (`@Environment(Pipeline.self) var pipeline` is already available; use `@Bindable var meeting = pipeline.meeting` inside the view body scope):

```swift
    // Meetings
    Section("Meetings") {
        @Bindable var meeting = pipeline.meeting
        LabeledContent("Save to") {
            HStack {
                Text((meeting.folderPath as NSString).abbreviatingWithTildeInPath)
                    .lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(.secondary)
                Button("Choose…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.canCreateDirectories = true
                    if panel.runModal() == .OK, let url = panel.url {
                        meeting.folderPath = url.path
                    }
                }
            }
        }
        Toggle("Keep audio recording (.m4a)", isOn: $meeting.keepAudio)
        Toggle("Generate summary with LLM", isOn: $meeting.generateSummary)
    }
```

- [ ] **Step 4: Compile check + full test suite**

Run the compile command and full tests. Expected: BUILD SUCCEEDED, all PASS.

- [ ] **Step 5: Commit**

```bash
git add ora/AppDelegate.swift ora/ContentView.swift
git commit -m "Meeting UI: menu toggle, recording status icon, settings section"
```

---

### Task 12: Install + manual test batch

**Files:** none (verification only)

- [ ] **Step 1: Full build, tests, install**

```bash
xcodebuild test -project ora.xcodeproj -scheme ora -destination 'platform=macOS'
./scripts/install.sh
```

- [ ] **Step 2: Manual test checklist** (report results to the user; do not mark items you cannot verify yourself)

1. **First meeting start** — menu → Start Meeting Recording: HUD shows diarization download (~250 MB, first run only); macOS prompts for System Audio Recording; grant it.
2. **Basic flow** — play a YouTube video (system channel) while speaking (mic). Watch HUD `● meeting mm:ss` + waveform + last-committed preview. Stop after ~2 min. Verify the `.md` in `~/Documents/ora-meetings/`: `You:` lines for your speech, `Speaker N:`/`Them:` for the video, plausible `[hh:mm:ss]` stamps, `# title`, `## Summary`, `.m4a` sibling, WAV gone.
3. **Diarization sanity** — play a two-person podcast for 3–4 min, no mic speech. Expect `Speaker 1` / `Speaker 2` alternation roughly matching turns. If everything lands on one speaker, check `DiarizationWorker` span offsets (see Task 7 verification note).
4. **Echo gate** — laptop speakers at normal volume, no headphones, play speech-heavy audio, stay silent. The transcript should NOT attribute the played speech to `You`. Then speak over it and confirm your speech still commits (gate must not eat genuine double-talk; if it does, raise `corrThreshold`).
5. **Push-to-talk during meeting** — mid-meeting F9 and F10 runs still work; HUD returns to the meeting line afterwards; meeting transcript unaffected.
6. **TCC denied path** — `tccutil reset AudioCapture studio.oio.ora`, restart, start a meeting, deny: HUD says mic-only, meeting still produces a transcript.
7. **Output-device switch** — start a meeting on built-in speakers, switch to AirPods mid-meeting: system-channel transcription continues after the switch (tap rebuild).
8. **Crash safety** — mid-meeting `kill -9` the app: the `.md` contains all committed segments; the `.wav` is playable.
9. **Abort/edge** — start a meeting with no mic available (unplug/pin a missing device): system-only mode works. Settings folder picker, keep-audio off (no audio files), summary off (no Summary section).

- [ ] **Step 3: Fix-forward**

Any failure: diagnose with `log stream --predicate 'subsystem == "studio.oio.ora"'`, fix, re-run the affected checklist item, commit fixes individually.

- [ ] **Step 4: Final commit / wrap-up**

Update `CLAUDE.md` with a "Meeting transcription" section describing the architecture (mirror the level of detail of the existing sections: components, the process-tap gotchas, the chunker/diarization parameters, the file format). Commit:

```bash
git add CLAUDE.md
git commit -m "Document meeting transcription architecture in CLAUDE.md"
```
