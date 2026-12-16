//
//  MeetingStartPrompt.swift
//  muesli
//
//  Small top-right panel shown when the user clicks "Start Meeting
//  Recording": one autofocused text field for optional meeting context
//  ("Interview with Alex", "end of day"). Return starts the meeting (empty
//  field = no context), Esc or clicking elsewhere cancels. Borderless
//  panels refuse key status by default and muesli is a background app, so the
//  panel overrides canBecomeKey and is made key without activating the app
//  (Spotlight-style) — typing needs key, unlike the HUD.
//

import AppKit

@MainActor
final class MeetingStartPrompt: NSObject {
    static let shared = MeetingStartPrompt()

    private final class KeyPanel: NSPanel {
        override var canBecomeKey: Bool { true }
    }

    private var panel: NSPanel?
    private var field: NSTextField?
    private var onCommit: ((String?) -> Void)?

    func show(onStart: @escaping (String?) -> Void) {
        dismiss()
        onCommit = onStart

        let width: CGFloat = 300
        let height: CGFloat = 96
        let frame = NSRect(x: 0, y: 0, width: width, height: height)
        let p = KeyPanel(contentRect: frame,
                         styleMask: [.borderless, .nonactivatingPanel],
                         backing: .buffered,
                         defer: true)
        p.isOpaque = false
        p.hasShadow = true
        p.level = .statusBar
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.backgroundColor = .clear
        p.delegate = self

        let container = NSView(frame: frame)
        let bg = NSVisualEffectView(frame: frame)
        bg.material = .hudWindow
        bg.state = .active
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 12
        bg.autoresizingMask = [.width, .height]
        container.addSubview(bg)

        let title = NSTextField(labelWithString: "Start meeting recording")
        title.font = .systemFont(ofSize: 13, weight: .medium)
        title.alignment = .center
        title.frame = NSRect(x: 16, y: height - 30, width: width - 32, height: 18)
        container.addSubview(title)

        let input = NSTextField(frame: NSRect(x: 16, y: height - 62, width: width - 32, height: 24))
        input.placeholderString = "context — e.g. Interview with Alex"
        input.font = .systemFont(ofSize: 12)
        input.bezelStyle = .roundedBezel
        input.delegate = self
        container.addSubview(input)

        let hint = NSTextField(labelWithString: "↩ start · esc cancel")
        hint.font = .systemFont(ofSize: 10)
        hint.textColor = .tertiaryLabelColor
        hint.alignment = .center
        hint.frame = NSRect(x: 16, y: 8, width: width - 32, height: 14)
        container.addSubview(hint)

        p.contentView = container
        if let screen = NSScreen.main {
            p.setFrameOrigin(NSPoint(x: screen.visibleFrame.maxX - width - 20,
                                     y: screen.visibleFrame.maxY - height - 28))
        }
        panel = p
        field = input
        p.makeKeyAndOrderFront(nil)
        p.makeFirstResponder(input)
    }

    var isShowing: Bool { panel != nil }

    func dismiss() {
        onCommit = nil
        panel?.orderOut(nil)
        panel = nil
        field = nil
    }

    private func commit() {
        let text = field?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let handler = onCommit
        dismiss()
        handler?(text.isEmpty ? nil : text)
    }
}

extension MeetingStartPrompt: NSTextFieldDelegate {
    func control(_ control: NSControl, textView: NSTextView,
                 doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            commit()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            dismiss()
            return true
        default:
            return false
        }
    }
}

extension MeetingStartPrompt: NSWindowDelegate {
    // Clicking anywhere else takes key away — treat as cancel, never as a
    // surprise recording start.
    func windowDidResignKey(_ notification: Notification) {
        dismiss()
    }
}
