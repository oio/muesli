//
//  MeetingSession.swift
//  muesli
//
//  Long-running meeting capture. It drains a microphone recorder and a
//  CoreAudio system tap, echo-gates the mic, sends silence-bounded chunks to
//  the gateway for transcription (MeetingTranscriber), and incrementally
//  persists transcript and stereo audio files. Nothing leaves this Mac but
//  the audio sent to the gateway (live chunks, and the mixdown for the
//  Nemotron refinement after the meeting); transcripts and audio stay in the
//  meetings folder.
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

    private let log = Logger(subsystem: "studio.oio.muesli", category: "Meeting")

    private(set) var state: State = .idle
    var isActive: Bool { isStarting || state != .idle }
    var elapsed: TimeInterval {
        if case .recording(let started) = state {
            return Date().timeIntervalSince(started)
        }
        return 0
    }
    @ObservationIgnored var onStateChange: (() -> Void)?
    /// User hid the meeting HUD via its minimize button; recording continues.
    /// While set, the drive tick stops re-showing the HUD. Cleared on the
    /// next meeting start or by the status menu's "Show Meeting HUD".
    var hudMinimized = false

    private static let folderKey = "meetingsFolder"
    private static let keepAudioKey = "meetingKeepAudio"
    var folderPath: String = UserDefaults.standard.string(forKey: MeetingSession.folderKey)
        ?? ("~/Documents/muesli-meetings" as NSString).expandingTildeInPath {
        didSet { UserDefaults.standard.set(folderPath, forKey: Self.folderKey) }
    }
    var keepAudio: Bool =
        (UserDefaults.standard.object(forKey: MeetingSession.keepAudioKey) as? Bool) ?? true {
        didSet { UserDefaults.standard.set(keepAudio, forKey: Self.keepAudioKey) }
    }
    private static let refineKey = "meetingRefineWithNemotron"
    /// Re-transcribe the recording with Nemotron (on the transcription server, through the
    /// gateway) after the meeting. It needs the recording's WAV, so it is
    /// skipped for meetings with no audio.
    var refineWithNemotron: Bool =
        (UserDefaults.standard.object(forKey: MeetingSession.refineKey) as? Bool) ?? true {
        didSet { UserDefaults.standard.set(refineWithNemotron, forKey: Self.refineKey) }
    }
    private static let recapKey = "meetingRecap"
    /// Put a recap at the top of the transcript once it is settled (after
    /// the refinement, or at once when there is none). A language model
    /// behind the gateway writes it.
    var recapEnabled: Bool =
        (UserDefaults.standard.object(forKey: MeetingSession.recapKey) as? Bool) ?? true {
        didSet { UserDefaults.standard.set(recapEnabled, forKey: Self.recapKey) }
    }
    private let gateway: GatewaySettings
    private let vocab: VocabStore
    private let refiner: NemotronRefiner
    private let recapper: MeetingRecapper
    /// Recaps run one after another, each after its transcript is settled.
    /// A chain of their own: a recap can wait a long time for the model and
    /// must not hold the next meeting's refinement back.
    private var recapChain: Task<Void, Never>?
    /// Recaps waiting or running, for quit and for updates.
    private var recapsPending = 0
    var isRecapping: Bool { recapsPending > 0 }
    /// Cancels the recap that is running now.
    private var cancelRunningRecap: (() -> Void)?
    /// Refinements run one after another, after their meeting is saved and
    /// while the next one may already be recording.
    private var refineChain: Task<Void, Never>?
    /// The refinement whose progress may be shown; progress callbacks from
    /// an older or finished one are ignored.
    private var refineShowing: UUID?
    /// The user closed the refinement's progress HUD; only its result is
    /// shown then.
    private var refineHUDHidden = false
    /// Refinements waiting or running, for quit.
    private var refinesPending = 0
    var isRefining: Bool { refinesPending > 0 }
    /// Cancels the refinement that is running now.
    private var cancelRunningRefine: (() -> Void)?
    /// The app is quitting: refinements and recaps still queued are dropped.
    private var refinesAbandoned = false
    private let selectedInputUID: () -> String?
    private let screenCapturer: ScreenCapturing
    /// While set, the drive tick leaves the HUD alone so a one-off notice
    /// ("screenshot added") is not overwritten 250 ms later.
    private var noticeUntil: Date?
    let diarization = DiarizationWorker()
    @ObservationIgnored private var transcriber: MeetingTranscriber!
    /// Decided at start: the speaker model was loaded in time. A model that
    /// finishes loading mid-meeting must not be fed from the middle (its
    /// spans would sit on the wrong clock), so this meeting stays You/Them.
    private var diarizationActive = false

    private let mic = MicRecorder()
    private let tap = SystemAudioTap()
    private var micChunker = SpeechChunker()
    private var systemChunker = SpeechChunker()
    private var echoGate = EchoGate()
    private var timeline = MeetingAudioTimeline()
    private var transcript: MeetingTranscriptWriter?
    private var audio: MeetingAudioWriter?

    private var isStarting = false
    private var driveTask: Task<Void, Never>?
    private var sttChain: Task<Void, Never>?
    private var diarizationPending: [Float] = []
    private var micLive = false
    private var tapLive = false
    /// Pending tap rebuild after an output-device change. The rebuild is
    /// debounced (device transitions, especially Bluetooth, take a moment to
    /// settle — an immediate rebuild fails with '!dev') and retried a few
    /// times before the meeting degrades to mic-only.
    private var tapRestartDeadline: Date?
    private var tapRestartAttempts = 0
    /// Mic-side resilience: AVCaptureSession is bound to one device at start
    /// and never migrates, so unplugging the headphones mid-meeting starves
    /// the channel silently. The watchdog detects the starvation and rebuilds
    /// the session against the current default input.
    private var micWatchdog = CaptureWatchdog()
    private var micRebuildInFlight = false
    private var ticksSinceFlush = 0
    private var diskFailureMessage: String?
    private var diskStopScheduled = false
    /// User-typed pre-meeting context ("Interview with Alex"): the
    /// transcript's title.
    private var meetingContext: String?
    /// The project chosen in the start prompt, for the transcript's header.
    private var meetingProject: String?

    init(
        client: GatewayClient,
        gateway: GatewaySettings,
        vocab: VocabStore,
        selectedInputUID: @escaping () -> String?,
        screenCapturer: ScreenCapturing = SystemScreenCapturer()
    ) {
        self.screenCapturer = screenCapturer
        self.gateway = gateway
        self.vocab = vocab
        refiner = NemotronRefiner(client: client)
        recapper = MeetingRecapper(client: client)
        self.selectedInputUID = selectedInputUID
        transcriber = MeetingTranscriber(
            client: client,
            config: { [gateway] in gateway.config },
            vocabRules: { [vocab] in vocab.rules },
            speakerSpans: { [weak self] in
                guard let self, self.diarizationActive else { return ([], false) }
                return (await self.diarization.allSpans(), await self.diarization.isAvailable)
            }
        )
        transcriber.onUnauthorized = { [weak self, gateway] in
            gateway.markUnauthorized()
            // The user has to see this one: bring a hidden HUD back.
            self?.hudMinimized = false
        }
    }

    /// Settings changed the gateway URL or key (or a test passed): resume
    /// sending if a 401 had halted it.
    func gatewaySettingsChanged() { transcriber.gatewaySettingsChanged() }

    func start(context: String? = nil, project: String? = nil) async {
        guard state == .idle, !isStarting else { return }
        let trimmedContext = context?.trimmingCharacters(in: .whitespacesAndNewlines)
        meetingContext = (trimmedContext?.isEmpty == false) ? trimmedContext : nil
        meetingProject = project
        guard gateway.isConfigured else {
            HUD.shared.show(GatewayError.notConfigured.userMessage, delay: 3)
            return
        }
        isStarting = true
        onStateChange?()
        defer {
            isStarting = false
            onStateChange?()
        }

        // Never hold a meeting up for the speaker model (a 236 MB download
        // on first run, started at launch): without it this meeting is
        // labelled You/Them.
        diarizationActive = await diarization.isLoaded
        if diarizationActive {
            await diarization.reset()
        } else {
            log.info("Speaker model not loaded yet; this meeting uses You/Them")
        }

        micLive = false
        tapLive = false
        if await mic.requestPermissionIfNeeded() {
            do {
                try await mic.start(pinnedUID: selectedInputUID())
                micLive = true
            } catch {
                log.error("Meeting mic failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        do {
            try tap.start()
            tapLive = true
        } catch {
            log.error("System tap failed: \(error.localizedDescription, privacy: .public)")
        }
        guard micLive || tapLive else {
            HUD.shared.show("meeting: no audio source available")
            return
        }

        let expandedFolder = (folderPath as NSString).expandingTildeInPath
        let folder = URL(fileURLWithPath: expandedFolder, isDirectory: true)
        let now = Date()
        do {
            transcript = try MeetingTranscriptWriter(folder: folder, date: now,
                                                     contextTitle: meetingContext,
                                                     project: meetingProject)
        } catch {
            if micLive { mic.stopInBackground() }
            tap.stop()
            micLive = false
            tapLive = false
            HUD.shared.show("meeting: cannot write to \(folder.lastPathComponent)")
            log.error("Transcript writer failed: \(error.localizedDescription, privacy: .public)")
            return
        }

        if let transcript {
            let wavURL = transcript.fileURL.deletingPathExtension().appendingPathExtension("wav")
            do {
                audio = try MeetingAudioWriter(wavURL: wavURL)
            } catch {
                log.error("Meeting audio writer failed: \(error.localizedDescription, privacy: .public)")
                transcript.cancel()
                self.transcript = nil
                if micLive { mic.stopInBackground() }
                tap.stop()
                micLive = false
                tapLive = false
                HUD.shared.show("meeting: cannot create recovery audio")
                return
            }
        }

        if let transcript { transcriber.begin(transcript: transcript) }

        if !tapLive {
            HUD.shared.show("system audio unavailable — recording mic only")
        } else if !micLive {
            HUD.shared.show("mic unavailable — recording system audio only")
        }

        micChunker = SpeechChunker()
        systemChunker = SpeechChunker()
        echoGate = EchoGate()
        timeline = MeetingAudioTimeline()
        diarizationPending = []
        hudMinimized = false
        tapRestartDeadline = nil
        tapRestartAttempts = 0
        micWatchdog = CaptureWatchdog()
        micRebuildInFlight = false
        ticksSinceFlush = 0
        diskFailureMessage = nil
        diskStopScheduled = false
        state = .recording(started: now)
        onStateChange?()

        driveTask = Task { [weak self] in
            while let self, !Task.isCancelled, case .recording = self.state {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { break }
                await self.tick()
            }
        }
    }

    /// The screenshot hotkey / menu item. In a recording meeting it adds a
    /// screenshot to the transcript at the current meeting-clock time; else
    /// it only shows a hint. Never blocks audio capture (the drive tick keeps
    /// running while the capture awaits).
    @discardableResult
    func takeScreenshot() async -> ScreenshotOutcome {
        guard case .recording = state, let transcript else {
            return notify(.notRecording)
        }
        let clock = Double(timeline.sampleCount) / 16_000
        let outcome = await ScreenshotTaker.take(
            at: clock, into: transcript, using: screenCapturer,
            stillRecording: { [weak self] in
                guard let self, case .recording = self.state else { return false }
                return self.transcript === transcript
            })
        if case .notRecording = outcome { return outcome }   // finalized meanwhile: stay quiet
        if case .failed(let why) = outcome {
            log.error("Screenshot failed: \(why, privacy: .public)")
        }
        return notify(outcome)
    }

    private func notify(_ outcome: ScreenshotOutcome) -> ScreenshotOutcome {
        HUD.shared.show(outcome.hudMessage, delay: outcome == .needsPermission ? 5 : 2)
        noticeUntil = Date().addingTimeInterval(outcome == .needsPermission ? 5 : 2)
        return outcome
    }

    func stop() async {
        guard case .recording(let started) = state else { return }
        let duration = max(0, Date().timeIntervalSince(started))
        state = .finalizing
        onStateChange?()
        HUD.shared.show("finalizing meeting…", autoHide: false)

        driveTask?.cancel()
        driveTask = nil

        // Close the tap before suspending on the mic, or system audio would
        // keep being recorded after the user pressed Stop.
        let systemTail = tapLive ? tap.drain() : []
        tap.stop()
        // A mic mid-rebuild has nothing to flush and its device may be stalled
        // for minutes: queue the teardown instead of making finalize wait.
        let micTail: [Float]
        if micLive, micRebuildInFlight {
            mic.stopInBackground()
            micTail = []
        } else {
            micTail = micLive ? await mic.stop() : []
        }
        micLive = false
        tapLive = false

        if diskFailureMessage == nil {
            let aligned = timeline.align(mic: micTail, system: systemTail, elapsed: duration)
            // The timeline's carry queues may still hold a channel's surplus
            // (cross-channel jitter) — emit it so no captured audio is lost.
            let leftover = timeline.flush()
            let micAll = aligned.mic + leftover.mic
            let systemAll = aligned.system + leftover.system
            let gatedTail = echoGate.process(mic: micAll, speaker: systemAll)
            do {
                try audio?.append(mic: gatedTail, system: systemAll)
            } catch {
                recordDiskFailure(error)
            }

            if diskFailureMessage == nil {
                var micChunks = micChunker.append(gatedTail)
                var systemChunks = systemChunker.append(systemAll)
                if let tail = micChunker.flush() { micChunks.append(tail) }
                if let tail = systemChunker.flush() { systemChunks.append(tail) }

                diarizationPending.append(contentsOf: systemAll)
                if !diarizationPending.isEmpty {
                    let pending = diarizationPending
                    diarizationPending = []
                    if diarizationActive { _ = await diarization.feed(pending) }
                }
                for chunk in micChunks { dispatch(chunk: chunk, channel: .mic) }
                for chunk in systemChunks { dispatch(chunk: chunk, channel: .system) }
            }
        }

        await sttChain?.value
        sttChain = nil
        if diskFailureMessage != nil {
            finishAfterDiskFailure()
            return
        }
        await finalize(duration: duration)
        state = .idle
        onStateChange?()
    }

    private func tick() async {
        guard case .recording(let started) = state else { return }

        // Drain before rebuilding: start() clears the tap's buffer.
        let systemBlock = tapLive ? tap.drain() : []
        if tapLive, tap.consumeRestartFlag() {
            tapRestartAttempts = 0
            tapRestartDeadline = Date().addingTimeInterval(1.0)
        }
        if tapLive, let deadline = tapRestartDeadline, Date() >= deadline {
            tap.stop()
            do {
                try tap.start()
                tapRestartDeadline = nil
                log.info("Tap rebuilt after output-device change")
            } catch {
                tapRestartAttempts += 1
                if tapRestartAttempts >= 5 {
                    tapRestartDeadline = nil
                    tapLive = false
                    log.error("Tap restart gave up after \(self.tapRestartAttempts) attempts: \(error.localizedDescription, privacy: .public)")
                    HUD.shared.show("system audio lost — recording mic only")
                } else {
                    tapRestartDeadline = Date().addingTimeInterval(1.0)
                    log.info("Tap rebuild attempt \(self.tapRestartAttempts) failed, retrying: \(error.localizedDescription, privacy: .public)")
                }
            }
        }

        let micBlock = micLive ? mic.drainSamples() : []
        // While a rebuild is in flight the mic is expected to be silent;
        // don't let the watchdog burn restart attempts on it.
        if micLive, !micRebuildInFlight {
            switch micWatchdog.observe(delivered: !micBlock.isEmpty) {
            case .none:
                break
            case .restart:
                log.info("Mic starved — rebuilding capture against current default input")
                // Off the main actor: in ora this rebuild once blocked for 5+
                // minutes after a Bluetooth headset vanished and froze the
                // app. The drive loop keeps ticking (mic reads as silence)
                // until the new session delivers.
                micRebuildInFlight = true
                let mic = self.mic
                let uid = selectedInputUID()
                Task { [weak self] in
                    do {
                        try await mic.restart(pinnedUID: uid)
                    } catch {
                        self?.log.error("Mic rebuild failed: \(error.localizedDescription, privacy: .public)")
                    }
                    self?.micRebuildInFlight = false
                }
            case .giveUp:
                micLive = false
                mic.stopInBackground()
                log.error("Mic did not recover — continuing system-audio-only")
                HUD.shared.show("mic lost — recording system audio only")
            }
        }
        let elapsed = Date().timeIntervalSince(started)
        let aligned = timeline.align(mic: micBlock, system: systemBlock, elapsed: elapsed)
        let gated = echoGate.process(mic: aligned.mic, speaker: aligned.system)
        do {
            try audio?.append(mic: gated, system: aligned.system)
            ticksSinceFlush += 1
            if ticksSinceFlush >= 4 {
                try audio?.flush()
                ticksSinceFlush = 0
            }
        } catch {
            recordDiskFailure(error)
            return
        }

        let micChunks = micChunker.append(gated)
        let systemChunks = systemChunker.append(aligned.system)
        diarizationPending.append(contentsOf: aligned.system)
        // Feed before dispatching a closed system chunk so its sentence labels
        // cannot race ahead of the corresponding diarization spans.
        if diarizationPending.count >= 5 * 16_000 || !systemChunks.isEmpty {
            let pending = diarizationPending
            diarizationPending = []
            if diarizationActive { _ = await diarization.feed(pending) }
            guard case .recording = state else { return }
        }

        for chunk in micChunks { dispatch(chunk: chunk, channel: .mic) }
        for chunk in systemChunks { dispatch(chunk: chunk, channel: .system) }

        if !hudMinimized, noticeUntil.map({ Date() >= $0 }) ?? true {
            let mic = self.mic
            let tap = self.tap
            var status = "● meeting \(Self.clock(Date().timeIntervalSince(started)))"
            if micLive, !tapLive {
                status += " · mic only"
            } else if tapLive, !micLive {
                status += " · system only"
            }
            // Gateway trouble outranks the source note: the label is one line.
            if transcriber.circuit.unauthorized {
                status = "● \(Self.clock(Date().timeIntervalSince(started))) · check API key"
            } else if transcriber.circuit.isOpen {
                status = "● \(Self.clock(Date().timeIntervalSince(started))) · gateway offline"
            }
            let lastCommittedLine = transcriber.lastCommittedLine
            HUD.shared.show(
                status,
                level: { max(mic.currentPeak, tap.currentPeak) },
                preview: lastCommittedLine.isEmpty ? nil : String(lastCommittedLine.suffix(120)),
                autoHide: false,
                onMinimize: { [weak self] in self?.hudMinimized = true }
            )
        }
    }

    private func dispatch(chunk: SpeechChunk, channel: MeetingChannel) {
        sttChain = Task { [previous = sttChain] in
            await previous?.value
            await self.transcribe(chunk: chunk, channel: channel)
        }
    }

    private func transcribe(chunk: SpeechChunk, channel: MeetingChannel) async {
        guard diskFailureMessage == nil else { return }
        do {
            try await transcriber.transcribe(chunk: chunk, channel: channel)
        } catch {
            recordDiskFailure(error)
        }
    }

    private func recordDiskFailure(_ error: Error) {
        guard diskFailureMessage == nil else { return }
        diskFailureMessage = error.localizedDescription
        log.error("Meeting disk write failed: \(error.localizedDescription, privacy: .public)")
        HUD.shared.show("meeting stopped · disk write failed", autoHide: false)
        if case .recording = state, !diskStopScheduled {
            diskStopScheduled = true
            Task { [weak self] in
                await self?.stop()
            }
        }
    }

    private func finishAfterDiskFailure() {
        audio?.cancel()
        audio = nil
        transcript?.cancel()
        transcript = nil
        transcriber.end()
        state = .idle
        onStateChange?()
        HUD.shared.show("meeting stopped · incremental transcript preserved")
    }

    private func finalize(duration: TimeInterval) async {
        guard let transcript else { return }
        defer {
            self.transcript = nil
            transcriber.end()
        }

        // Chunks the gateway did not take during the meeting get one more go,
        // re-cut from the meeting WAV (frame index = meeting clock).
        if !transcriber.failed.isEmpty, let audio {
            let count = transcriber.failed.count
            HUD.shared.show("retrying \(count) untranscribed part\(count == 1 ? "" : "s")…",
                            autoHide: false)
            do {
                try await transcriber.retryFailed { chunk in
                    try audio.readChannel(chunk.channel.wavChannel,
                                          startFrame: chunk.startSample,
                                          frameCount: chunk.sampleCount)
                }
            } catch {
                log.error("Writing retried lines failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        let stillFailed = transcriber.failed.count

        if transcriber.remoteSpeakersSeen.count <= 1 {
            for index in transcript.segments.indices
            where transcript.segments[index].label.hasPrefix("Speaker ") {
                transcript.segments[index].label = "Them"
            }
        }

        var modelLine = "\(transcriber.lastModel ?? "gateway") (gateway)"
        if diarizationActive { modelLine += " · sortformer-4spk-v2.1" }

        // The refinement needs both channels of the WAV, which is about to
        // be encoded away (or removed): read them now. It runs after the
        // meeting is saved.
        var channels: (mic: [Float], system: [Float])?
        if refineWithNemotron, let audio, gateway.config != nil, !transcriber.circuit.unauthorized,
           transcript.segments.contains(where: { $0.kind != .screenshot }) {
            do {
                try audio.flush()
                let url = audio.wavURL
                let read = try await Task.detached(priority: .userInitiated) {
                    try TranscriptRefinement.readMeetingWAV(url)
                }.value
                if !read.mic.isEmpty { channels = read }
            } catch {
                log.error("Reading the recording for refinement failed, keeping Parakeet: \(error.localizedDescription, privacy: .public)")
            }
        }

        var transcriptSaved = true
        do {
            try transcript.finalize(duration: duration, modelLine: modelLine)
        } catch {
            transcriptSaved = false
            log.error("Finalize failed: \(error.localizedDescription, privacy: .public)")
        }

        // With parts still untranscribed the audio is the only copy of what
        // was said there: keep it whatever the setting says.
        let keepThisAudio = keepAudio || stillFailed > 0
        if let audio {
            if keepThisAudio {
                // Off the main actor: an hour-long meeting is a ~230 MB WAV and
                // the AAC encode takes seconds. The writer is single-owner and
                // nothing else touches it after the drive loop stops.
                nonisolated(unsafe) let writer = audio
                do {
                    _ = try await Task.detached(priority: .utility) {
                        try writer.finishAndEncodeM4A()
                    }.value
                } catch {
                    log.error("m4a encode failed (keeping wav): \(error.localizedDescription, privacy: .public)")
                    audio.cancel()
                }
            } else {
                audio.cancel()
                try? FileManager.default.removeItem(at: audio.wavURL)
            }
        }
        audio = nil

        var savedMessage = stillFailed > 0
            ? "meeting saved · \(stillFailed) part\(stillFailed == 1 ? "" : "s") not transcribed, audio kept"
            : "meeting saved → \(transcript.folderURL.lastPathComponent)"
        // The user edited transcript.md during the recording: it was left
        // alone and the transcript is in a file next to it.
        let editedWhileRecording = transcriptSaved && transcript.savedURL != transcript.fileURL
        if editedWhileRecording {
            savedMessage += " · transcript edited meanwhile, saved as \(transcript.savedURL.lastPathComponent)"
        }
        if !transcriptSaved {
            HUD.shared.show("meeting finalize failed · incremental transcript preserved", delay: 4)
        } else if let channels {
            // The files are saved; the refinement replaces the transcript
            // when (and if) it succeeds.
            var spans: [SpeakerSpan] = []
            if diarizationActive, await diarization.isAvailable {
                spans = await diarization.allSpans()
            }
            scheduleRefine(RefineRequest(
                transcript: transcript, mic: channels.mic, system: channels.system,
                spans: spans, duration: duration, diarized: diarizationActive,
                savedMessage: savedMessage))
        } else {
            HUD.shared.show(savedMessage, delay: stillFailed > 0 || editedWhileRecording ? 5 : 1.2)
            // No refinement: the live transcript is the final one.
            scheduleRecap(transcript)
        }
    }

    // MARK: - Nemotron refinement

    private struct RefineRequest {
        let transcript: MeetingTranscriptWriter
        let mic: [Float]
        let system: [Float]
        /// Live Sortformer spans of this meeting, on the meeting clock.
        let spans: [SpeakerSpan]
        let duration: TimeInterval
        let diarized: Bool
        /// What the HUD says about the saved meeting if the refinement fails.
        let savedMessage: String
    }

    private func scheduleRefine(_ request: RefineRequest) {
        refinesPending += 1
        refineChain = Task { [previous = refineChain] in
            await previous?.value
            if !self.refinesAbandoned { await self.refine(request) }
            // Refined or not, the transcript is settled now. Queued before
            // the count drops, so there is no idle moment between the two.
            self.scheduleRecap(request.transcript)
            self.refinesPending -= 1
        }
    }

    /// Quit: give up every refinement and wait until the running one has
    /// told the gateway to cancel its job (a few seconds at most), so the
    /// job does not hold one of the key's slots after the app is gone. The
    /// saved Parakeet transcripts stay.
    /// The same goes for recaps; a transcript without one stays as it is.
    func abandonRefinements() async {
        guard isRefining || isRecapping else { return }
        refinesAbandoned = true
        cancelRunningRefine?()
        cancelRunningRecap?()
        refineChain?.cancel()
        recapChain?.cancel()
        await refineChain?.value
        await recapChain?.value
    }

    /// Refinement HUD lines never cover a meeting that is being recorded or
    /// finalized.
    private func showRefineHUD(_ text: String, autoHide: Bool = false, delay: TimeInterval = 1.2) {
        guard state == .idle, !isStarting else { return }
        if autoHide {
            HUD.shared.show(text, delay: delay)
        } else if !refineHUDHidden {
            // Progress stays up for minutes: let the user put it away.
            HUD.shared.show(text, autoHide: false,
                            onMinimize: { [weak self] in self?.refineHUDHidden = true })
        }
    }

    /// Replaces the live Parakeet segments of a saved meeting with a Nemotron
    /// re-transcription of its recording and rewrites the transcript. Any
    /// failure leaves the saved Parakeet transcript as it is.
    private func refine(_ request: RefineRequest) async {
        guard let config = gateway.config else {
            showRefineHUD(request.savedMessage, autoHide: true)
            return
        }
        let started = Date()
        let id = UUID()
        refineShowing = id
        refineHUDHidden = false
        // Long enough to read that (and where) the meeting was saved.
        showRefineHUD("\(request.savedMessage) · refining…")
        try? await Task.sleep(for: .seconds(2))
        guard !refinesAbandoned else { return }
        let refiner = self.refiner
        let (mic, system, spans) = (request.mic, request.system, request.spans)
        do {
            let report: @Sendable (RefineProgress) -> Void = { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard let self, self.refineShowing == id else { return }
                    self.showRefineHUD(progress.hudText)
                }
            }
            let work = Task.detached(priority: .utility) {
                let output = try await refiner.transcribe(mic: mic, system: system, config: config,
                                                          progress: report)
                let segments = TranscriptRefinement.segments(TranscriptRefinement.label(
                    words: output.words, mic: mic, system: system, spans: spans))
                return (segments, output.model)
            }
            cancelRunningRefine = { work.cancel() }
            defer { cancelRunningRefine = nil }
            let (refined, model) = try await work.value
            refineShowing = nil
            // Nothing recognized while Parakeet heard speech: trust Parakeet.
            guard !refined.isEmpty else {
                log.error("Nemotron returned no words; keeping the Parakeet transcript")
                showRefineHUD("\(request.savedMessage) · not refined", autoHide: true, delay: 4)
                return
            }
            let transcript = request.transcript
            let rules = vocab.rules
            // Screenshots stay; speech and failure markers are replaced (the
            // refinement heard the whole recording).
            let segments = transcript.segments.filter { $0.kind == .screenshot }
                + refined.compactMap { seg in
                    let text = TranscriptPostProcessor.applyingVocabulary(seg.text, rules: rules)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    return text.isEmpty
                        ? nil : .init(start: seg.start, end: seg.end, label: seg.label, text: text)
                }
            var modelLine = model ?? NemotronRefiner.modelName
            if request.diarized { modelLine += " · sortformer-4spk-v2.1" }
            // The writer takes the new segments only if the write succeeds:
            // after a failed one the recap is made from the saved transcript.
            let written = try transcript.rewriteFinal(duration: request.duration, modelLine: modelLine,
                                                      segments: segments)
            log.info("Nemotron refinement: \(refined.count) segments in \(Int(Date().timeIntervalSince(started)))s")
            let inPlace = written == transcript.savedURL
            showRefineHUD(inPlace
                          ? "transcript refined ✓"
                          : "transcript edited meanwhile · refined copy saved next to it",
                          autoHide: true, delay: inPlace ? 2 : 5)
        } catch {
            refineShowing = nil
            guard !refinesAbandoned else { return }
            let why = (error as? GatewayError)?.userMessage ?? String(describing: error)
            log.error("Nemotron refinement failed, keeping Parakeet: \(why, privacy: .public)")
            showRefineHUD("\(request.savedMessage) · not refined", autoHide: true, delay: 4)
        }
    }

    // MARK: - Recap

    /// Queue a recap for a transcript that will not change any more.
    private func scheduleRecap(_ transcript: MeetingTranscriptWriter) {
        guard recapEnabled, !refinesAbandoned, let config = gateway.config else { return }
        recapsPending += 1
        recapChain = Task { [previous = recapChain] in
            await previous?.value
            if !self.refinesAbandoned { await self.recap(transcript, config: config) }
            self.recapsPending -= 1
        }
    }

    /// Asks the gateway for a recap and puts it at the top of the saved
    /// transcript. A failure to make one leaves the transcript as it is: a
    /// log line, nothing on screen. When the recap was made, the log says
    /// which file got it and which did not (`RecapWrite.summary`).
    private func recap(_ transcript: MeetingTranscriptWriter, config: GatewayConfig) async {
        let started = Date()
        let recapper = self.recapper
        let work = Task { try await transcript.addRecap(using: recapper, config: config) }
        cancelRunningRecap = { work.cancel() }
        defer { cancelRunningRecap = nil }
        do {
            let result = try await work.value
            let seconds = Int(Date().timeIntervalSince(started))
            if result.hasFailures {
                log.error("Recap made in \(seconds)s: \(result.summary, privacy: .public)")
            } else {
                log.info("Recap made in \(seconds)s: \(result.summary, privacy: .public)")
            }
            guard let message = result.hudMessage else { return }
            // Not over a refinement's progress line of a later meeting.
            if refineShowing == nil {
                showRefineHUD(message, autoHide: true, delay: result.hasFailures ? 5 : 2)
            }
        } catch RecapError.nothingToRecap {
            log.info("No recap: too little was said")
        } catch {
            guard !refinesAbandoned else { return }
            let why = (error as? GatewayError)?.userMessage ?? String(describing: error)
            log.error("No recap made, transcript left as it is: \(why, privacy: .public)")
        }
    }

    private static func clock(_ time: TimeInterval) -> String {
        let seconds = max(0, Int(time))
        return seconds >= 3_600
            ? String(
                format: "%d:%02d:%02d",
                seconds / 3_600,
                (seconds % 3_600) / 60,
                seconds % 60
            )
            : String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}
