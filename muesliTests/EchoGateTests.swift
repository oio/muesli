//
//  EchoGateTests.swift
//  muesliTests
//

import Foundation
import Testing
@testable import muesli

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

    @Test func doubleTalkPassesThrough() {
        let gate = EchoGate()
        let spk = speech(16_000, seed: 0.13)
        let local = speech(16_000, seed: 0.41)
        let mic = zip(spk, local).map { 0.3 * $0 + $1 }
        _ = gate.process(mic: [], speaker: spk)
        let out = gate.process(mic: mic, speaker: [])
        #expect(out == mic)
    }

    /// Regression test for the vacuous residual-ratio threshold: room echo is
    /// never a clean single-lag copy. Two decorrelated reflection paths cap
    /// the best single-lag correlation around 0.8 — which must still trip the
    /// gate. (The old corr ≥ 0.55 AND sqrt(1-corr²) ≤ 0.45 condition
    /// collapsed to corr ≥ 0.893 and let this straight through.)
    @Test func multipathEchoWithoutLocalSpeechIsZeroed() {
        let gate = EchoGate()
        // Deterministic white noise: shifted copies are uncorrelated, unlike
        // sines, so the two paths genuinely compete.
        var state: UInt32 = 1
        let spk: [Float] = (0..<16_000).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return (Float(state >> 8) / Float(1 << 24) - 0.5) * 0.4
        }
        var mic = [Float](repeating: 0, count: 16_000)
        for i in 0..<mic.count {
            if i >= 800 { mic[i] += 0.2 * spk[i - 800] }
            if i >= 2_400 { mic[i] += 0.15 * spk[i - 2_400] }
        }
        _ = gate.process(mic: [], speaker: spk)
        let out = gate.process(mic: mic, speaker: [])
        #expect(out.allSatisfy { $0 == 0 })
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
