//
//  SpeechChunkerTests.swift
//  muesliTests
//

import Foundation
import Testing
@testable import muesli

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
