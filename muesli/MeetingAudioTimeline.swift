//
//  MeetingAudioTimeline.swift
//  muesli
//
//  Keeps independently drained mic and system capture on one shared sample
//  timeline. The two sources deliver with independent buffer phase, so a
//  naive per-tick max-and-pad inserts micro-silence into whichever channel
//  delivered less that tick and monotonically inflates the clock. Instead,
//  each channel's surplus is carried in a queue and only min(mic, system)
//  frames are emitted per tick — cross-channel jitter is absorbed losslessly.
//  Silence is injected only when the emitted clock falls a full stall
//  threshold (~1 s) behind the wall clock (a genuinely dead channel, or
//  both), and then in one contiguous block, so a stalled side becomes
//  silence instead of shortening the other channel's transcript,
//  diarization, or recovery-audio clock.
//

import Foundation

nonisolated struct MeetingAudioTimeline {
    /// Frames emitted so far on the shared meeting clock.
    private(set) var sampleCount = 0
    private let sampleRate: Double
    private let stallThresholdSamples: Int
    private var micQueue: [Float] = []
    private var systemQueue: [Float] = []

    init(sampleRate: Double = MicRecorder.sampleRate, stallThreshold: TimeInterval = 1.0) {
        self.sampleRate = sampleRate
        self.stallThresholdSamples = Int(stallThreshold * sampleRate)
    }

    mutating func align(
        mic: [Float],
        system: [Float],
        elapsed: TimeInterval
    ) -> (mic: [Float], system: [Float]) {
        micQueue.append(contentsOf: mic)
        systemQueue.append(contentsOf: system)

        var frames = min(micQueue.count, systemQueue.count)
        if frames == 0 {
            // One (or both) channels delivered nothing that is emittable yet.
            // Brief gaps are just buffer phase — wait. Only once the emitted
            // clock is a full stall threshold behind the wall clock do we
            // declare a stall and pad the dead side in one contiguous block.
            let wallDeficit = Int(max(0, elapsed) * sampleRate) - sampleCount
            if wallDeficit > stallThresholdSamples {
                let leader = max(micQueue.count, systemQueue.count)
                frames = leader > 0 ? min(leader, wallDeficit) : wallDeficit
            }
        }
        guard frames > 0 else { return ([], []) }
        sampleCount += frames
        return (Self.pop(&micQueue, frames), Self.pop(&systemQueue, frames))
    }

    /// Emit everything still queued (meeting stop), zero-padded to equal
    /// length so the final WAV append stays frame-aligned.
    mutating func flush() -> (mic: [Float], system: [Float]) {
        let frames = max(micQueue.count, systemQueue.count)
        guard frames > 0 else { return ([], []) }
        sampleCount += frames
        return (Self.pop(&micQueue, frames), Self.pop(&systemQueue, frames))
    }

    /// Take `frames` from the queue's head, zero-padding past its end.
    private static func pop(_ queue: inout [Float], _ frames: Int) -> [Float] {
        let real = min(queue.count, frames)
        var out = Array(queue.prefix(real))
        queue.removeFirst(real)
        if out.count < frames {
            out.append(contentsOf: repeatElement(0, count: frames - out.count))
        }
        return out
    }
}
