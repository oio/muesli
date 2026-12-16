//
//  MicRecorder.swift
//  muesli
//
//  Captures 16 kHz mono Float audio from a specific input device. Uses
//  AVCaptureSession + AVCaptureDeviceInput rather than AVAudioEngine because
//  the engine's input node does not reliably honor a forced device on macOS:
//  setting kAudioOutputUnitProperty_CurrentDevice succeeds, HAL ResumeIO
//  returns 0, but no buffers ever flow for BT devices like AirPods. Capture
//  sessions select by AVCaptureDevice directly and bypass that whole path.
//

import Foundation
@preconcurrency import AVFoundation
import CoreMedia
import os

nonisolated final class MicRecorder: NSObject, @unchecked Sendable {
    static let sampleRate: Double = 16_000

    private let log = Logger(subsystem: "studio.oio.muesli", category: "Mic")
    private let lock = NSLock()
    private var samples: [Float] = []
    private var _peak: Float = 0

    // Accessed only on controlQueue.
    private var session: AVCaptureSession?
    /// Serializes every session start/stop off the main thread.
    /// `AVCaptureSession.startRunning()` is blocking, and in ora a session
    /// rebuild right after a Bluetooth headset's input vanished once stalled
    /// for over five minutes: on the main actor that froze the whole app
    /// mid-meeting. (Which call inside the rebuild stalled was not captured.)
    /// Serial order also guarantees a stop enqueued after a start/restart
    /// runs after it.
    private let controlQueue = DispatchQueue(label: "studio.oio.muesli.audio.control",
                                             qos: .userInitiated)
    private let captureQueue = DispatchQueue(label: "studio.oio.muesli.audio.capture",
                                              qos: .userInteractive)

    // Accessed only on captureQueue.
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?

    // Per-press counters. All touched on captureQueue only, snapshotted in
    // stop() under captureQueue.sync. Reset in start().
    private struct CaptureStats {
        var buffersIn = 0
        var buffersDroppedFmtDesc = 0
        var buffersDroppedZeroFrames = 0
        var buffersDroppedASBD = 0
        var buffersDroppedCopy = 0
        var lastCopyStatus: OSStatus = noErr
        var buffersDroppedConvert = 0
        var lastConvertError: String = ""
        var buffersOK = 0
        var maxPeak: Float = 0
        var preDropped = 0  // from captureOutput(_:didDrop:from:)
        var lastPreDropReason: String = ""
    }
    private var stats = CaptureStats()
    private let targetFormat: AVAudioFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16_000,
        channels: 1,
        interleaved: false
    )!

    /// Most recent buffer's peak amplitude (0…1). Updated on the capture queue,
    /// read on the main thread by the HUD waveform.
    var currentPeak: Float {
        lock.lock(); defer { lock.unlock() }
        return _peak
    }

    /// Returns the samples accumulated since the last drain and clears the
    /// buffer. Used by the meeting drive loop so a long recording doesn't
    /// grow the array unboundedly.
    func drainSamples() -> [Float] {
        lock.lock(); defer { lock.unlock() }
        let copy = samples
        samples.removeAll(keepingCapacity: true)
        return copy
    }

    func requestPermissionIfNeeded() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    /// `pinnedUID` is the user's "force this device" choice. When nil we use
    /// `AVCaptureDevice.default(for: .audio)` — which on macOS reliably tracks
    /// the system default at session-creation time (unlike AVAudioEngine).
    func start(pinnedUID: String? = nil) async throws {
        try await onControlQueue { try self.startSession(pinnedUID: pinnedUID) }
    }

    /// Tears down the current session and starts a fresh one against
    /// `pinnedUID` as one control-queue operation, so a `stop()` issued while
    /// the rebuild is in flight can't slip in between and leave a live
    /// session behind.
    func restart(pinnedUID: String? = nil) async throws {
        try await onControlQueue {
            _ = self.stopSession()
            try self.startSession(pinnedUID: pinnedUID)
        }
    }

    /// Stops capture and returns everything recorded since `start`. Waits for
    /// any start/restart already queued ahead of it.
    @discardableResult
    func stop() async -> [Float] {
        await withCheckedContinuation { cont in
            controlQueue.async { cont.resume(returning: self.stopSession()) }
        }
    }

    /// Fire-and-forget `stop()` for synchronous callers. Enqueued
    /// immediately, so it stays ordered against later starts.
    func stopInBackground() {
        controlQueue.async { _ = self.stopSession() }
    }

    private func onControlQueue(_ work: @escaping @Sendable () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            controlQueue.async {
                do {
                    try work()
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    private func startSession(pinnedUID: String?) throws {
        // Defensive: never stack two live sessions (the old one would keep
        // the device locked and the orange mic indicator on).
        if session != nil { _ = stopSession() }
        lock.lock()
        samples.removeAll(keepingCapacity: true)
        _peak = 0
        lock.unlock()

        let device = resolveDevice(pinnedUID: pinnedUID)
        guard let device else {
            throw NSError(domain: "MicRecorder", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "No input device available."])
        }
        log.info("Selected device: \(device.localizedName, privacy: .public) (uid \(device.uniqueID, privacy: .public))")

        let session = AVCaptureSession()
        session.beginConfiguration()

        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: device)
        } catch {
            session.commitConfiguration()
            throw error
        }
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            throw NSError(domain: "MicRecorder", code: 5,
                          userInfo: [NSLocalizedDescriptionKey: "Cannot add input \(device.localizedName) to capture session."])
        }
        session.addInput(input)

        // Reset converter; native format is read from the first sample buffer.
        captureQueue.sync {
            self.converter = nil
            self.inputFormat = nil
            self.stats = CaptureStats()
        }

        let output = AVCaptureAudioDataOutput()
        // Pin delivery to Float32 mono. We do NOT set `AVSampleRateKey` — on
        // macOS that key is silently ignored in many configurations, so we'd
        // think we got 16 kHz but actually be holding native-rate samples.
        // The remaining keys (format / bit depth / float-vs-int / channel
        // count) ARE honored, and pinning them prevents CMIO's internal
        // converter from racing with the device on first-buffer delivery.
        // Without this pin we observed CMIO occasionally negotiating Int16
        // (flags=12, bitsPerCh=16) and then failing to rebuild its converter
        // ('AudioConverterSetProperty(dbca) failed' + a flood of -12731
        // 'RequiredParameterMissing'), at which point CMIO continues to
        // deliver metadata-valid but all-zero PCM — looks fine to our delegate
        // (in==ok) but transcribes as silence. Pinning Float32 mono picks the
        // path CMIO is happy with.
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVNumberOfChannelsKey: 1,
        ]
        output.setSampleBufferDelegate(self, queue: captureQueue)
        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            throw NSError(domain: "MicRecorder", code: 6,
                          userInfo: [NSLocalizedDescriptionKey: "Cannot add audio data output to capture session."])
        }
        session.addOutput(output)

        session.commitConfiguration()
        session.startRunning()
        self.session = session
    }

    private func stopSession() -> [Float] {
        if let session {
            session.stopRunning()
            // Explicit teardown — without this, macOS keeps the orange mic
            // indicator on between presses because the session retains its
            // AVCaptureDeviceInput (and therefore the device lock) past
            // stopRunning, and the captureQueue's pending sample-buffer
            // blocks keep the session itself alive past `session = nil`.
            session.beginConfiguration()
            for output in session.outputs {
                if let audioOutput = output as? AVCaptureAudioDataOutput {
                    audioOutput.setSampleBufferDelegate(nil, queue: nil)
                }
                session.removeOutput(output)
            }
            for input in session.inputs {
                session.removeInput(input)
            }
            session.commitConfiguration()
        }
        session = nil
        var snapshot = CaptureStats()
        captureQueue.sync {
            converter = nil
            inputFormat = nil
            snapshot = stats
        }
        log.info("""
            Capture stats: in=\(snapshot.buffersIn, privacy: .public) ok=\(snapshot.buffersOK, privacy: .public) \
            maxPeak=\(snapshot.maxPeak, privacy: .public) \
            preDropped=\(snapshot.preDropped, privacy: .public) (\(snapshot.lastPreDropReason, privacy: .public)) \
            zeroFrames=\(snapshot.buffersDroppedZeroFrames, privacy: .public) \
            noFmtDesc=\(snapshot.buffersDroppedFmtDesc, privacy: .public) \
            badASBD=\(snapshot.buffersDroppedASBD, privacy: .public) \
            copyFail=\(snapshot.buffersDroppedCopy, privacy: .public) (last=\(snapshot.lastCopyStatus, privacy: .public)) \
            convertFail=\(snapshot.buffersDroppedConvert, privacy: .public) (last=\(snapshot.lastConvertError, privacy: .public))
            """)
        // Silent capture detection: many buffers came through but every one
        // was effectively zero. CMIO is in the broken-converter state and
        // the device is emitting metadata-valid silence. Caller doesn't see
        // this otherwise (samples is non-empty, just all zeros → "no speech
        // detected"), so flag it explicitly.
        if snapshot.buffersOK > 5 && snapshot.maxPeak < 0.0005 {
            log.error("Silent capture: \(snapshot.buffersOK, privacy: .public) buffers delivered but maxPeak=\(snapshot.maxPeak, privacy: .public) — CMIO converter likely failed; device may need reconnection")
        }
        lock.lock(); defer { lock.unlock() }
        let copy = samples
        samples.removeAll(keepingCapacity: false)
        _peak = 0
        return copy
    }

    /// Last pinned UID we logged a "not connected" notice for. Resets when the
    /// pinned device successfully resolves (so a reconnect / re-disconnect
    /// re-logs once).
    private var loggedMissingPinnedUID: String?

    private func resolveDevice(pinnedUID: String?) -> AVCaptureDevice? {
        if let pinnedUID,
           let dev = AVCaptureDevice(uniqueID: pinnedUID),
           dev.hasMediaType(.audio) {
            loggedMissingPinnedUID = nil
            return dev
        }
        if let pinnedUID, loggedMissingPinnedUID != pinnedUID {
            log.info("Pinned device \(pinnedUID, privacy: .public) not connected; using system default until it reappears")
            loggedMissingPinnedUID = pinnedUID
        }
        return AVCaptureDevice.default(for: .audio)
    }
}

extension MicRecorder: nonisolated AVCaptureAudioDataOutputSampleBufferDelegate {
    nonisolated func captureOutput(_ output: AVCaptureOutput,
                                    didOutput sampleBuffer: CMSampleBuffer,
                                    from connection: AVCaptureConnection) {
        stats.buffersIn += 1
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            stats.buffersDroppedFmtDesc += 1
            return
        }

        let frameCount = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frameCount > 0 else {
            stats.buffersDroppedZeroFrames += 1
            return
        }

        // Lazily build the AVAudioConverter once we know the device's native
        // format. Rebuild if the format changes mid-session (BT route change).
        if converter == nil
            || inputFormat?.sampleRate != asbdPtr.pointee.mSampleRate
            || inputFormat?.channelCount != asbdPtr.pointee.mChannelsPerFrame {
            var asbd = asbdPtr.pointee
            guard let inFormat = AVAudioFormat(streamDescription: &asbd) else {
                stats.buffersDroppedASBD += 1
                return
            }
            converter = AVAudioConverter(from: inFormat, to: targetFormat)
            inputFormat = inFormat
            log.info("Capture format: \(inFormat.sampleRate, privacy: .public) Hz, \(inFormat.channelCount, privacy: .public) ch, formatID=\(asbd.mFormatID, privacy: .public), flags=\(asbd.mFormatFlags, privacy: .public), bitsPerCh=\(asbd.mBitsPerChannel, privacy: .public) → resampling to 16 kHz mono")
        }
        guard let inFormat = inputFormat, let converter else { return }

        guard let inBuffer = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: frameCount) else {
            stats.buffersDroppedASBD += 1
            return
        }
        inBuffer.frameLength = frameCount
        let copyStatus = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer, at: 0, frameCount: Int32(frameCount), into: inBuffer.mutableAudioBufferList)
        guard copyStatus == noErr else {
            stats.buffersDroppedCopy += 1
            stats.lastCopyStatus = copyStatus
            return
        }

        let ratio = targetFormat.sampleRate / inFormat.sampleRate
        let outCapacity = AVAudioFrameCount(Double(frameCount) * ratio + 1024)
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else { return }

        var error: NSError?
        var delivered = false
        // .noDataNow (not .endOfStream) keeps the resampler's internal state
        // alive across buffers — flushing on every call produces glitchy /
        // unintelligible audio at the receiving end.
        let status = converter.convert(to: outBuffer, error: &error) { _, statusPtr in
            if delivered { statusPtr.pointee = .noDataNow; return nil }
            delivered = true
            statusPtr.pointee = .haveData
            return inBuffer
        }
        if status == .error || error != nil {
            stats.buffersDroppedConvert += 1
            stats.lastConvertError = error?.localizedDescription ?? "status=.error"
            return
        }

        guard let channel = outBuffer.floatChannelData else { return }
        let chunk = Array(UnsafeBufferPointer(start: channel[0], count: Int(outBuffer.frameLength)))
        guard !chunk.isEmpty else { return }

        var peak: Float = 0
        for s in chunk {
            let a = s < 0 ? -s : s
            if a > peak { peak = a }
        }

        lock.lock()
        samples.append(contentsOf: chunk)
        _peak = peak
        lock.unlock()
        stats.buffersOK += 1
        if peak > stats.maxPeak { stats.maxPeak = peak }
    }

    nonisolated func captureOutput(_ output: AVCaptureOutput,
                                    didDrop sampleBuffer: CMSampleBuffer,
                                    from connection: AVCaptureConnection) {
        stats.preDropped += 1
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first,
           let reason = first[kCMSampleBufferAttachmentKey_DroppedFrameReason] as? String {
            stats.lastPreDropReason = reason
        }
    }
}
