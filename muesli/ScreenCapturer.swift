//
//  ScreenCapturer.swift
//  muesli
//
//  Taking the screenshot, behind a protocol so tests use a fake. The real
//  one captures the display under the mouse pointer with ScreenCaptureKit,
//  without any interaction, and leaves muesli's own windows (the HUD) out.
//  Needs the Screen Recording permission.
//

import AppKit
import CoreGraphics
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

nonisolated enum ScreenCaptureError: Error, Equatable {
    case noDisplay
    case encodingFailed
}

protocol ScreenCapturing: Sendable {
    /// Whether Screen Recording is already granted. Never prompts.
    var hasPermission: Bool { get }
    /// Ask macOS for the permission (the first call shows the system dialog;
    /// it does not block).
    func requestPermission()
    /// PNG data of the display under the mouse pointer.
    func capturePNG() async throws -> Data
}

struct SystemScreenCapturer: ScreenCapturing {
    var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    func requestPermission() { _ = CGRequestScreenCaptureAccess() }

    func capturePNG() async throws -> Data {
        let displayID = await MainActor.run { Self.displayUnderPointer() }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == displayID })
                ?? content.displays.first else { throw ScreenCaptureError.noDisplay }
        // muesli's own windows (the HUD, a start prompt) stay out of the picture.
        let own = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
        let config = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        config.width = Int(filter.contentRect.width * scale)
        config.height = Int(filter.contentRect.height * scale)
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        return try Self.pngData(image)
    }

    @MainActor
    private static func displayUnderPointer() -> CGDirectDisplayID? {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        return (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?
            .uint32Value
    }

    static func pngData(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { throw ScreenCaptureError.encodingFailed }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw ScreenCaptureError.encodingFailed }
        return data as Data
    }
}

/// What a press did, for the HUD.
nonisolated enum ScreenshotOutcome: Equatable {
    case added(relativePath: String)
    case notRecording
    case needsPermission
    case failed(String)

    var hudMessage: String {
        switch self {
        case .added: "screenshot added"
        case .notRecording: "start a meeting to add screenshots"
        case .needsPermission: "allow Screen Recording for muesli in System Settings, then press again"
        case .failed(let why): "screenshot failed: \(why)"
        }
    }
}

/// The capture-and-record step, free of UI so it is testable: capture, write
/// the PNG next to the transcript, add the entry. The caller supplies the
/// meeting-clock time of the press.
enum ScreenshotTaker {
    @MainActor
    static func take(at clock: Double,
                     into transcript: MeetingTranscriptWriter,
                     using capturer: ScreenCapturing,
                     stillRecording: @MainActor () -> Bool = { true }) async -> ScreenshotOutcome {
        guard capturer.hasPermission else {
            capturer.requestPermission()
            return .needsPermission
        }
        do {
            let png = try await capturer.capturePNG()
            // The meeting may have been finalized while the capture ran; its
            // transcript file is closed then.
            guard stillRecording() else { return .notRecording }
            let (url, relative) = try transcript.reserveScreenshotURL(at: clock)
            try png.write(to: url, options: .atomic)
            try transcript.appendScreenshot(at: clock, relativePath: relative)
            return .added(relativePath: relative)
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
