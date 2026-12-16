//
//  SpeechChunker.swift
//  muesli
//
//  Energy-gated speech chunk boundaries for meeting transcription. Splits a
//  continuous 16 kHz stream into 3–30 s chunks at silence, so each chunk can
//  be sent to the gateway once and committed as final (30 s is far inside
//  the gateway's 10 min / 25 MiB limits). Deliberately not a VAD model:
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
