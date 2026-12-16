//
//  MeetingAudioWriter.swift
//  muesli
//
//  Rolling stereo WAV during a meeting (L = echo-gated mic, R = system audio),
//  16-bit PCM 16 kHz, header patched on every flush so a crash always leaves a
//  playable file. Finalize re-encodes to AAC (.m4a) and deletes the WAV.
//  The WAV is also the source for retrying chunks the gateway failed on.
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

    func append(mic: [Float], system: [Float]) throws {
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
        try handle.write(contentsOf: data)
        dataBytes += UInt32(data.count)
    }

    /// Patch the RIFF/data sizes and fsync. Call ~1× per second.
    func flush() throws {
        let end = try handle.offset()
        var riffSize = UInt32(36) + dataBytes
        var dSize = dataBytes
        try handle.seek(toOffset: 4)
        try handle.write(contentsOf: Data(bytes: &riffSize, count: 4))
        try handle.seek(toOffset: 40)
        try handle.write(contentsOf: Data(bytes: &dSize, count: 4))
        try handle.seek(toOffset: end)
        try handle.synchronize()
    }

    /// Read back one channel (0 = mic, 1 = system) of what was written so
    /// far, as 16 kHz mono floats. Frame indices are the meeting clock, the
    /// same one SpeechChunk.startSample counts on, so a chunk that failed to
    /// transcribe can be re-cut from here at finalize. Short reads (asking
    /// past the end) return what exists.
    func readChannel(_ channel: Int, startFrame: Int, frameCount: Int) throws -> [Float] {
        precondition(channel == 0 || channel == 1)
        try flush()
        let totalFrames = Int(dataBytes) / 4
        let first = max(0, min(startFrame, totalFrames))
        let count = max(0, min(frameCount, totalFrames - first))
        guard count > 0 else { return [] }
        let reader = try FileHandle(forReadingFrom: wavURL)
        defer { try? reader.close() }
        try reader.seek(toOffset: UInt64(44 + first * 4))
        let data = try reader.read(upToCount: count * 4) ?? Data()
        let frames = data.count / 4
        var out = [Float](repeating: 0, count: frames)
        data.withUnsafeBytes { raw in
            for i in 0..<frames {
                let v = raw.loadUnaligned(fromByteOffset: i * 4 + channel * 2, as: Int16.self)
                out[i] = Float(Int16(littleEndian: v)) / 32_767
            }
        }
        return out
    }

    func finishAndEncodeM4A() throws -> URL {
        try flush()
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
        try? flush()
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
    nonisolated mutating func append(uint32 v: UInt32) {
        var x = v.littleEndian
        append(Data(bytes: &x, count: 4))
    }

    nonisolated mutating func append(uint16 v: UInt16) {
        var x = v.littleEndian
        append(Data(bytes: &x, count: 2))
    }
}
