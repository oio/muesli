//
//  MeetingAudioWriterTests.swift
//  muesliTests
//

import AVFoundation
import Foundation
import Testing
@testable import muesli

struct MeetingAudioWriterTests {
    private func tempWav() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-audio-\(UUID().uuidString).wav")
    }

    @Test func writesReadableStereoWav() throws {
        let url = tempWav()
        let w = try MeetingAudioWriter(wavURL: url)
        let mic = [Float](repeating: 0.5, count: 16_000)
        let sys = [Float](repeating: -0.5, count: 16_000)
        try w.append(mic: mic, system: sys)
        try w.flush()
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
        try w.append(mic: [Float](repeating: 0.5, count: 1_000), system: [])
        try w.flush()
        w.cancel()
        let file = try AVAudioFile(forReading: url)
        #expect(file.length == 1_000)
    }

    @Test func encodesM4AAndDeletesWav() throws {
        let url = tempWav()
        let w = try MeetingAudioWriter(wavURL: url)
        try w.append(mic: [Float](repeating: 0.2, count: 32_000),
                     system: [Float](repeating: 0.1, count: 32_000))
        try w.flush()
        let m4a = try w.finishAndEncodeM4A()
        #expect(FileManager.default.fileExists(atPath: m4a.path))
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(m4a.pathExtension == "m4a")
        let encoded = try AVAudioFile(forReading: m4a)
        #expect(encoded.length > 0)
    }

    @Test func readsBackOneChannelOnTheMeetingClock() throws {
        let url = tempWav()
        let w = try MeetingAudioWriter(wavURL: url)
        // Two appends, as the 250 ms drive tick does: 1 s then 1 s.
        try w.append(mic: [Float](repeating: 0.25, count: 16_000),
                     system: [Float](repeating: -0.25, count: 16_000))
        try w.append(mic: [Float](repeating: 0.5, count: 16_000),
                     system: [Float](repeating: -0.5, count: 16_000))
        let mic = try w.readChannel(0, startFrame: 15_990, frameCount: 20)
        #expect(mic.count == 20)
        #expect(abs(mic[0] - 0.25) < 0.001)
        #expect(abs(mic[19] - 0.5) < 0.001)
        let system = try w.readChannel(1, startFrame: 15_990, frameCount: 20)
        #expect(abs(system[0] + 0.25) < 0.001)
        #expect(abs(system[19] + 0.5) < 0.001)
        // Past the end: what exists, never a throw or garbage.
        #expect(try w.readChannel(0, startFrame: 31_990, frameCount: 100).count == 10)
        #expect(try w.readChannel(0, startFrame: 40_000, frameCount: 100).isEmpty)
        // Reading back must not disturb later appends.
        try w.append(mic: [0.75], system: [0])
        #expect(abs(try w.readChannel(0, startFrame: 32_000, frameCount: 1)[0] - 0.75) < 0.001)
        w.cancel()
    }

    @Test func writeFailurePropagates() throws {
        let url = tempWav()
        let w = try MeetingAudioWriter(wavURL: url)
        w.cancel()
        #expect(throws: (any Error).self) {
            try w.append(mic: [0.1], system: [0.2])
        }
    }
}
