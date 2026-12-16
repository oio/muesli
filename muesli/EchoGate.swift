//
//  EchoGate.swift
//  muesli
//
//  Cheap stand-in for AEC during meeting capture: when the user is on laptop
//  speakers, the remote participants' voices leak into the mic and would be
//  transcribed twice (and attributed to "You"). Each ~120 ms mic sub-block is
//  cross-correlated against the recent speaker signal over a range of lags;
//  a sub-block that is mostly a delayed copy of the speaker is zeroed.
//
//  Sub-block granularity is the double-talk protection: while the user talks
//  over an echo, their own speech dominates most sub-blocks' energy and the
//  correlation stays below threshold, while echo-only stretches (the user's
//  pauses) still trip it. Do NOT add a second threshold derived from the
//  same projection (e.g. a residual ratio of sqrt(1 - corr^2)) — it is
//  mathematically equivalent to raising corrThreshold and once silently
//  disabled the gate entirely. Headphone users never trigger any of this.
//

import Foundation

nonisolated final class EchoGate {
    struct Config: Sendable {
        var maxLagSamples = 8_000            // search up to 500 ms of delay
        var lagStep = 80                     // 5 ms steps
        var corrThreshold: Float = 0.55      // normalized |correlation| that trips the gate
        var micRMSFloor: Float = 0.0025
        var speakerRMSFloor: Float = 0.01
        var subBlockSamples = 1_920          // 120 ms gate granularity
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
        let historyTail = speakerHistory.suffix(mic.count + cfg.maxLagSamples)
        guard rms(historyTail) >= cfg.speakerRMSFloor else { return mic }

        var out = mic
        // mic[i] is simultaneous with speakerHistory[alignedStart + i].
        let alignedStart = speakerHistory.count - mic.count
        var blockStart = 0
        while blockStart < mic.count {
            let blockEnd = min(blockStart + cfg.subBlockSamples, mic.count)
            if rms(mic[blockStart..<blockEnd]) >= cfg.micRMSFloor,
               bestCorrelation(mic, blockStart: blockStart, blockEnd: blockEnd,
                               alignedStart: alignedStart) >= cfg.corrThreshold {
                for i in blockStart..<blockEnd { out[i] = 0 }
            }
            blockStart = blockEnd
        }
        return out
    }

    /// Max |correlation| of one mic sub-block against the speaker signal over
    /// the configured lag range. Early-outs once the threshold is reached.
    private func bestCorrelation(
        _ mic: [Float],
        blockStart: Int,
        blockEnd: Int,
        alignedStart: Int
    ) -> Float {
        var best: Float = 0
        var lag = 0
        while lag <= cfg.maxLagSamples {
            // mic[i] vs speaker signal `lag` samples earlier.
            let micStart = max(blockStart, lag - alignedStart)
            let speakerStart = alignedStart + micStart - lag
            let count = min(blockEnd - micStart, speakerHistory.count - speakerStart)
            if count > 0, speakerStart >= 0 {
                let c = correlation(
                    mic, micOffset: micStart,
                    speakerHistory, speakerOffset: speakerStart,
                    count: count
                )
                if c > best { best = c }
                if best >= cfg.corrThreshold { break }
            }
            lag += cfg.lagStep
        }
        return best
    }

    private func correlation(
        _ a: [Float],
        micOffset: Int,
        _ b: [Float],
        speakerOffset: Int,
        count: Int
    ) -> Float {
        var dot: Float = 0, ea: Float = 0, eb: Float = 0
        for i in 0..<count {
            let x = a[micOffset + i], y = b[speakerOffset + i]
            dot += x * y
            ea += x * x
            eb += y * y
        }
        let denom = (ea * eb).squareRoot()
        return denom > 1e-9 ? abs(dot / denom) : 0
    }

    private func rms<S: Sequence>(_ s: S) -> Float where S.Element == Float {
        var sum: Float = 0, n = 0
        for v in s { sum += v * v; n += 1 }
        return n > 0 ? (sum / Float(n)).squareRoot() : 0
    }
}
