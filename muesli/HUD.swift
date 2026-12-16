//
//  HUD.swift
//  muesli
//

import AppKit

struct HUDBadge {
    let text: String
    let color: NSColor

}

extension NSColor {
    /// Build an sRGB color from a Catppuccin Mocha hex literal.
    static func mocha(_ hex: UInt32) -> NSColor {
        let r = CGFloat((hex >> 16) & 0xff) / 255
        let g = CGFloat((hex >> 8)  & 0xff) / 255
        let b = CGFloat( hex        & 0xff) / 255
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
    }

    /// Crust (dark) on light pastels, Base text (light) on dark fills.
    var pillForegroundOnSelf: NSColor {
        guard let rgb = usingColorSpace(.sRGB) else { return .white }
        let l = 0.299 * rgb.redComponent + 0.587 * rgb.greenComponent + 0.114 * rgb.blueComponent
        return l > 0.55 ? .mocha(0x11111b) : .mocha(0xcdd6f4)
    }
}

/// The HUD panel is borderless and nonactivating; dragging it is enabled via
/// `isMovableByWindowBackground`, which asks the clicked view whether the
/// window may move. Layer-backed `NSView`/`NSVisualEffectView` can answer
/// "no", so both override `mouseDownCanMoveWindow` explicitly.
private final class DraggableContainerView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
}

private final class DraggableEffectView: NSVisualEffectView {
    override var mouseDownCanMoveWindow: Bool { true }
}

/// The panel never becomes key and muesli is a background app, so every click is a first mouse that `NSButton`
/// refuses by default.
private final class FirstMouseButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Three vertical bars that animate to the level returned by `levelProvider`.
/// Each bar smooths the level with a different time constant so the cluster
/// looks alive instead of all moving in lockstep.
final class HUDWaveform: NSView {
    var levelProvider: (() -> Float)?

    private var timer: Timer?
    private var levels: [CGFloat] = [0.0, 0.0, 0.0]
    /// Smoothing per bar — outer bars trail, middle bar reacts fast.
    private let smoothing: [CGFloat] = [0.65, 0.35, 0.65]

    func start() {
        timer?.invalidate()
        let t = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        levels = [0, 0, 0]
        needsDisplay = true
    }

    private func tick() {
        let raw = CGFloat(levelProvider?() ?? 0)
        // Perceptual curve: sqrt maps quiet speech (peaks ~0.01–0.05) into a
        // visible range while still allowing loud bursts to top out near 1.
        // Linear gain alone made soft talkers register as "no signal".
        let scaled = min(1.0, sqrt(max(0, raw)) * 2.5)
        for i in 0..<levels.count {
            let s = smoothing[i]
            levels[i] = levels[i] * s + scaled * (1 - s)
        }
        needsDisplay = true
    }

    override var isFlipped: Bool { false }

    override func draw(_ dirty: NSRect) {
        let barW: CGFloat = 4
        let gap: CGFloat = 10
        let totalW = barW * 3 + gap * 2
        let x0 = (bounds.width - totalW) / 2
        let cy = bounds.height / 2
        let maxH: CGFloat = bounds.height
        let minH: CGFloat = 4

        NSColor.labelColor.withAlphaComponent(0.85).setFill()
        for i in 0..<3 {
            let lv = max(0, min(1, levels[i]))
            let h = max(minH, lv * maxH)
            let x = x0 + CGFloat(i) * (barW + gap)
            let r = NSRect(x: x, y: cy - h / 2, width: barW, height: h)
            let path = NSBezierPath(roundedRect: r, xRadius: barW / 2, yRadius: barW / 2)
            path.fill()
        }
    }
}

final class HUD {
    static let shared = HUD()

    private var panel: NSPanel?
    private var label: NSTextField?
    private var pillBg: NSView?
    private var pillLabel: NSTextField?
    private var waveform: HUDWaveform?
    private var previewLabel: NSTextField?
    private var minimizeButton: NSButton?
    private var onMinimize: (@MainActor @Sendable () -> Void)?
    private var pendingHide: DispatchWorkItem?
    /// Top-left corner the user dragged the panel to; `nil` = default
    /// top-right placement. Anchoring the top-left keeps height changes
    /// growing downward so layout switches don't make the panel jump.
    private var customTopLeft: NSPoint?
    /// Frame we last positioned the panel at. If the panel's actual frame
    /// differs at the next `show`, the user dragged it in between — adopt
    /// that spot. (Polling beats `didMoveNotification` here: no observer
    /// sendability ceremony, and `show` runs every ~250 ms during meetings.)
    private var lastSetOrigin: NSPoint?

    private let panelWidth:   CGFloat = 240
    private let baseHeight:   CGFloat = 52
    private let pilledHeight: CGFloat = 80
    private let waveHeight:   CGFloat = 78
    private let wavePilledHeight: CGFloat = 106
    private let waveAreaHeight: CGFloat = 26
    private let pillHeight:   CGFloat = 22
    private let previewAreaHeight: CGFloat = 34
    private let pillFont = NSFont.systemFont(ofSize: 11, weight: .semibold)

    private func ensurePanel() {
        guard panel == nil else { return }
        let initialFrame = NSRect(x: 0, y: 0, width: panelWidth, height: pilledHeight)
        let p = NSPanel(
            contentRect: initialFrame,
            styleMask: [.nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        p.isOpaque = false
        p.hasShadow = true
        p.level = .statusBar
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.backgroundColor = .clear
        p.isMovableByWindowBackground = true

        let container = DraggableContainerView(frame: initialFrame)

        let bg = DraggableEffectView(frame: initialFrame)
        bg.material = .hudWindow
        bg.state = .active
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 12
        bg.autoresizingMask = [.width, .height]
        container.addSubview(bg)

        let label = NSTextField(labelWithString: "")
        label.alignment = .center
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.usesSingleLineMode = true
        label.lineBreakMode = .byTruncatingTail
        container.addSubview(label)

        let preview = NSTextField(wrappingLabelWithString: "")
        preview.font = .systemFont(ofSize: 11)
        preview.textColor = .secondaryLabelColor
        preview.maximumNumberOfLines = 2
        preview.lineBreakMode = .byTruncatingHead
        preview.alignment = .center
        preview.isHidden = true
        container.addSubview(preview)

        let pill = NSView()
        pill.wantsLayer = true
        pill.layer?.cornerRadius = pillHeight / 2
        pill.isHidden = true
        container.addSubview(pill)

        let pillLabel = NSTextField(labelWithString: "")
        pillLabel.alignment = .center
        pillLabel.font = pillFont
        pillLabel.usesSingleLineMode = true
        pillLabel.lineBreakMode = .byTruncatingTail
        pill.addSubview(pillLabel)

        let wave = HUDWaveform()
        wave.isHidden = true
        container.addSubview(wave)

        let minimize = FirstMouseButton(
            image: NSImage(systemSymbolName: "minus.circle.fill",
                           accessibilityDescription: "hide meeting HUD") ?? NSImage(),
            target: self,
            action: #selector(minimizeClicked))
        minimize.isBordered = false
        minimize.contentTintColor = .tertiaryLabelColor
        minimize.toolTip = "Hide — recording continues"
        minimize.isHidden = true
        container.addSubview(minimize)

        p.contentView = container
        self.panel = p
        self.label = label
        self.pillBg = pill
        self.pillLabel = pillLabel
        self.waveform = wave
        self.previewLabel = preview
        self.minimizeButton = minimize
    }

    @objc private func minimizeClicked() {
        let action = onMinimize
        hide()
        action?()
    }

    func show(_ text: String,
              badge: HUDBadge? = nil,
              level: (@MainActor @Sendable () -> Float)? = nil,
              preview: String? = nil,
              autoHide: Bool = true,
              delay: TimeInterval = 1.2,
              onMinimize: (@MainActor @Sendable () -> Void)? = nil) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.ensurePanel()

            // Adopt a user drag: the panel not being where we last put it
            // means the user moved it — keep that placement from now on.
            // Checked before setContentSize so the resize can't confuse it.
            if let current = self.panel?.frame, let last = self.lastSetOrigin,
               current.origin != last {
                self.customTopLeft = NSPoint(x: current.minX, y: current.maxY)
            }

            self.label?.stringValue = text

            let hasWave = level != nil
            let hasPill = badge != nil
            let hasPreview = preview != nil
            var height: CGFloat = {
                switch (hasWave, hasPill) {
                case (true, true):   return self.wavePilledHeight
                case (true, false):  return self.waveHeight
                case (false, true):  return self.pilledHeight
                case (false, false): return self.baseHeight
                }
            }()
            if hasPreview { height += self.previewAreaHeight }
            let size = NSSize(width: self.panelWidth, height: height)
            self.panel?.setContentSize(size)
            self.label?.frame = NSRect(x: 16,
                                       y: height - 36,
                                       width: size.width - 32,
                                       height: 22)

            if let preview {
                self.previewLabel?.isHidden = false
                self.previewLabel?.stringValue = preview
                self.previewLabel?.frame = NSRect(
                    x: 16,
                    y: height - 36 - self.previewAreaHeight + 2,
                    width: size.width - 32,
                    height: self.previewAreaHeight - 4)
            } else {
                self.previewLabel?.isHidden = true
                self.previewLabel?.stringValue = ""
            }

            if let badge {
                let textSize = (badge.text as NSString)
                    .size(withAttributes: [.font: self.pillFont])
                let pillW = min(size.width - 28, max(60, ceil(textSize.width) + 22))
                let pillX = (size.width - pillW) / 2
                let pillY: CGFloat = 10

                self.pillBg?.isHidden = false
                self.pillBg?.layer?.backgroundColor = badge.color.cgColor
                self.pillBg?.frame = NSRect(x: pillX, y: pillY,
                                            width: pillW, height: self.pillHeight)

                // Vertically center text inside the pill: shrink the label to
                // its intrinsic height and offset by half the slack. NSTextField
                // draws at the baseline within its frame, so a fully-tall label
                // looks bottom-anchored (the original bug).
                let labelH = ceil(textSize.height) + 2
                let labelY = floor((self.pillHeight - labelH) / 2)
                self.pillLabel?.stringValue = badge.text
                self.pillLabel?.textColor = badge.color.pillForegroundOnSelf
                self.pillLabel?.frame = NSRect(x: 0, y: labelY,
                                               width: pillW, height: labelH)
            } else {
                self.pillBg?.isHidden = true
            }

            if let level {
                let waveY: CGFloat = hasPill ? (10 + self.pillHeight + 6) : 14
                self.waveform?.frame = NSRect(x: 16, y: waveY,
                                              width: size.width - 32,
                                              height: self.waveAreaHeight)
                self.waveform?.isHidden = false
                self.waveform?.levelProvider = level
                self.waveform?.start()
            } else {
                self.waveform?.stop()
                self.waveform?.levelProvider = nil
                self.waveform?.isHidden = true
            }

            self.onMinimize = onMinimize
            if onMinimize != nil {
                self.minimizeButton?.isHidden = false
                self.minimizeButton?.frame = NSRect(x: size.width - 26,
                                                    y: height - 24,
                                                    width: 18, height: 18)
            } else {
                self.minimizeButton?.isHidden = true
            }

            var origin: NSPoint?
            if let custom = self.customTopLeft {
                let target = NSPoint(x: custom.x, y: custom.y - size.height)
                // Drop the custom spot if a display change left it offscreen.
                if NSScreen.screens.contains(where: {
                    $0.frame.intersects(NSRect(origin: target, size: size))
                }) {
                    origin = target
                } else {
                    self.customTopLeft = nil
                }
            }
            if origin == nil, let screen = NSScreen.main {
                origin = NSPoint(x: screen.visibleFrame.maxX - size.width - 20,
                                 y: screen.visibleFrame.maxY - size.height - 28)
            }
            if let origin {
                self.panel?.setFrameOrigin(origin)
                self.lastSetOrigin = origin
            }
            self.panel?.orderFrontRegardless()

            self.pendingHide?.cancel()
            if autoHide {
                let work = DispatchWorkItem { [weak self] in
                    self?.waveform?.stop()
                    self?.panel?.orderOut(nil)
                }
                self.pendingHide = work
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            }
        }
    }

    func hide() {
        DispatchQueue.main.async { [weak self] in
            self?.pendingHide?.cancel()
            self?.waveform?.stop()
            self?.panel?.orderOut(nil)
        }
    }
}
