//
//  SystemAudioTap.swift
//  muesli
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

@preconcurrency import AVFoundation
import CoreAudio
import Foundation
import os

nonisolated final class SystemAudioTap: @unchecked Sendable {
    /// Also filtered out of the input-device picker (AudioDevices.listInputs):
    /// private aggregates still enumerate inside their owning process, and we
    /// must never let the tap be selected as a microphone.
    static let aggregateName = "muesli-audio-tap"

    private let log = Logger(subsystem: "studio.oio.muesli", category: "SystemTap")
    private let lock = NSLock()
    private var samples: [Float] = []
    private var _peak: Float = 0
    private var _needsRestart = false

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var outputListenerInstalled = false
    private let queue = DispatchQueue(label: "studio.oio.muesli.audio.tap", qos: .userInteractive)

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
        let value = _needsRestart
        _needsRestart = false
        return value
    }

    func start() throws {
        stop()
        lock.lock()
        samples.removeAll()
        _peak = 0
        // A fresh tap already matches the current output device. Without this
        // reset, a device change between meetings leaves the flag armed and
        // the next meeting's first tick tears down a healthy tap — and if the
        // rebuild races the device transition ('!dev'), the whole meeting
        // silently loses system audio. This happened in the field.
        _needsRestart = false
        lock.unlock()

        let description = CATapDescription(monoGlobalTapButExcludeProcesses: [])
        description.name = Self.aggregateName
        description.isPrivate = true

        var tap = AudioObjectID(kAudioObjectUnknown)
        var error = AudioHardwareCreateProcessTap(description, &tap)
        guard error == noErr else {
            throw NSError(domain: "SystemAudioTap", code: Int(error), userInfo: [
                NSLocalizedDescriptionKey: "System-audio tap creation failed (\(error)) — check System Settings → Privacy & Security → Screen & System Audio Recording."
            ])
        }
        tapID = tap

        // The tap's ASBD tells us the true source format (rate follows the
        // user's output device; mono because the tap is a mono mixdown).
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        error = AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &asbd)
        guard error == noErr, let inputFormat = AVAudioFormat(streamDescription: &asbd) else {
            stop()
            throw NSError(domain: "SystemAudioTap", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Could not read tap format (\(error))."])
        }
        queue.sync {
            tapFormat = inputFormat
            converter = AVAudioConverter(from: inputFormat, to: targetFormat)
        }
        log.info("Tap format: \(inputFormat.sampleRate, privacy: .public) Hz, \(inputFormat.channelCount, privacy: .public) ch → 16 kHz mono")

        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey as String: Self.aggregateName,
            kAudioAggregateDeviceUIDKey as String: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey as String: true,
            kAudioAggregateDeviceTapAutoStartKey as String: true,
            kAudioAggregateDeviceTapListKey as String: [
                [kAudioSubTapUIDKey as String: description.uuid.uuidString]
            ],
        ]
        var aggregate = AudioObjectID(kAudioObjectUnknown)
        error = AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &aggregate)
        guard error == noErr else {
            stop()
            throw NSError(domain: "SystemAudioTap", code: Int(error),
                          userInfo: [NSLocalizedDescriptionKey: "Aggregate device creation failed (\(error))."])
        }
        aggregateID = aggregate

        error = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregate, queue) { [weak self] _, inputData, _, _, _ in
            self?.handleInput(inputData)
        }
        guard error == noErr, procID != nil else {
            stop()
            throw NSError(domain: "SystemAudioTap", code: Int(error),
                          userInfo: [NSLocalizedDescriptionKey: "IOProc creation failed (\(error))."])
        }
        error = AudioDeviceStart(aggregate, procID)
        guard error == noErr else {
            stop()
            throw NSError(domain: "SystemAudioTap", code: Int(error),
                          userInfo: [NSLocalizedDescriptionKey: "AudioDeviceStart failed (\(error))."])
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
    private func handleInput(_ audioBufferList: UnsafePointer<AudioBufferList>) {
        guard let inputFormat = tapFormat, let converter else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: audioBufferList))
        guard let buffer = buffers.first, let data = buffer.mData else { return }
        let bytesPerFrame = Int(inputFormat.streamDescription.pointee.mBytesPerFrame)
        guard bytesPerFrame > 0 else { return }
        let frames = AVAudioFrameCount(Int(buffer.mDataByteSize) / bytesPerFrame)
        guard frames > 0,
              let inputBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: frames) else { return }
        inputBuffer.frameLength = frames
        memcpy(inputBuffer.audioBufferList.pointee.mBuffers.mData, data, Int(buffer.mDataByteSize))

        let ratio = targetFormat.sampleRate / inputFormat.sampleRate
        let outputCapacity = AVAudioFrameCount(Double(frames) * ratio + 1_024)
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outputCapacity) else { return }
        var delivered = false
        // .noDataNow (not .endOfStream) — same resampler-continuity rule as
        // MicRecorder; flushing per callback scrambles the audio.
        let status = converter.convert(to: outputBuffer, error: nil) { _, statusPointer in
            if delivered {
                statusPointer.pointee = .noDataNow
                return nil
            }
            delivered = true
            statusPointer.pointee = .haveData
            return inputBuffer
        }
        guard status != .error, let channel = outputBuffer.floatChannelData else { return }
        let chunk = Array(UnsafeBufferPointer(start: channel[0], count: Int(outputBuffer.frameLength)))
        guard !chunk.isEmpty else { return }
        var peak: Float = 0
        for sample in chunk {
            let magnitude = sample < 0 ? -sample : sample
            if magnitude > peak { peak = magnitude }
        }
        lock.lock()
        samples.append(contentsOf: chunk)
        _peak = peak
        lock.unlock()
    }

    private func installOutputListenerIfNeeded() {
        guard !outputListenerInstalled else { return }
        outputListenerInstalled = true
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, queue
        ) { [weak self] _, _ in
            guard let self else { return }
            self.lock.lock()
            self._needsRestart = true
            self.lock.unlock()
            self.log.info("Default output device changed — tap restart requested")
        }
    }
}
