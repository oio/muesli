//
//  MeetingStartPrompt.swift
//  muesli
//
//  Small top-right panel shown when the user clicks "Start Meeting
//  Recording": an autofocused text field for optional meeting context
//  ("Interview with Alex", "end of day") and, below it, one for an optional
//  project. Return starts the meeting from either field (empty = none), Tab
//  moves between them, Esc or clicking elsewhere cancels.
//
//  The project field completes from the shared project list as you type:
//  the rest of the first project that starts with the typed text appears
//  selected, so typing on replaces it and Return or Tab takes it. ↓ and ↑
//  step through the projects that match. A name that is not in the list is
//  simply kept; the caller adds it to the list.
//
//  Borderless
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

    /// Tells when it takes the focus (Tab or a click): a text field's
    /// delegate only hears of the first change after that.
    private final class FocusField: NSTextField {
        var onFocus: (() -> Void)?
        override func becomeFirstResponder() -> Bool {
            let became = super.becomeFirstResponder()
            if became { onFocus?() }
            return became
        }
    }

    private var panel: NSPanel?
    private var field: NSTextField?
    private var projectField: NSTextField?
    private var onCommit: ((String?, String?) -> Void)?
    /// The shared list, asked for at every keystroke: it can change while
    /// the prompt is open (the fetch started when it opened comes back).
    private var projects: () -> [String] = { [] }
    /// What the user typed into the project field, without the completion.
    private var typedProject = ""
    /// Where ↓/↑ stand among the projects matching `typedProject`.
    private var cycleIndex: Int?

    /// `projects` supplies the names to complete from. `onStart` gets the
    /// context line and the project as typed, each nil when left empty.
    func show(projects: @escaping () -> [String] = { [] },
              onStart: @escaping (_ context: String?, _ project: String?) -> Void) {
        dismiss()
        onCommit = onStart
        self.projects = projects

        let width: CGFloat = 300
        let height: CGFloat = 126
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

        let project = FocusField(frame: NSRect(x: 16, y: height - 92, width: width - 32, height: 24))
        project.onFocus = { [weak self] in self?.resetCompletion() }
        project.placeholderString = "project — optional"
        project.font = .systemFont(ofSize: 12)
        project.bezelStyle = .roundedBezel
        project.delegate = self
        container.addSubview(project)
        input.nextKeyView = project
        project.nextKeyView = input

        let hint = NSTextField(labelWithString: "↩ start · ⇥ project · ↓ list · esc cancel")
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
        projectField = project
        p.makeKeyAndOrderFront(nil)
        p.makeFirstResponder(input)
    }

    var isShowing: Bool { panel != nil }

    func dismiss() {
        onCommit = nil
        panel?.orderOut(nil)
        panel = nil
        field = nil
        projectField = nil
        projects = { [] }
        typedProject = ""
        cycleIndex = nil
    }

    private func commit() {
        let text = field?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // A completion that is still selected counts: it is what the field shows.
        let project = projectField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let handler = onCommit
        dismiss()
        handler?(text.isEmpty ? nil : text, project.isEmpty ? nil : project)
    }

    /// The project field is entered again: what was typed before no longer
    /// says anything (its text is selected and about to be replaced), so
    /// the next keystroke completes and ↓/↑ start from the whole list.
    private func resetCompletion() {
        typedProject = ""
        cycleIndex = nil
    }

    /// Put `rest` after the typed text, selected.
    private func showCompletion(_ rest: String, in editor: NSTextView) {
        let typedLength = (typedProject as NSString).length
        editor.string = typedProject + rest
        editor.setSelectedRange(NSRange(location: typedLength, length: (rest as NSString).length))
    }

    /// ↓/↑ in the project field: step through the projects that start with
    /// the typed text (all of them when nothing is typed).
    private func cycle(by step: Int, in editor: NSTextView) {
        let rests = ProjectNames.completions(for: typedProject, in: projects())
        guard !rests.isEmpty else { return }
        let next: Int
        if let cycleIndex {
            next = (cycleIndex + step + rests.count) % rests.count
        } else {
            next = step > 0 ? 0 : rests.count - 1
        }
        cycleIndex = next
        showCompletion(rests[next], in: editor)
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
        case #selector(NSResponder.moveDown(_:)) where control === projectField:
            cycle(by: 1, in: textView)
            return true
        case #selector(NSResponder.moveUp(_:)) where control === projectField:
            cycle(by: -1, in: textView)
            return true
        default:
            return false
        }
    }

    /// The first change after the project field was entered (Tab away and
    /// back, a click): forget the earlier typing, so this keystroke counts
    /// as text that grew and is completed. Sent before `controlTextDidChange`.
    func controlTextDidBeginEditing(_ notification: Notification) {
        guard let control = notification.object as? NSTextField, control === projectField else { return }
        resetCompletion()
    }

    /// Typing in the project field: complete it. Only when the text grew
    /// (so deleting a completion does not bring it straight back), the caret
    /// is at the end, and no input method is composing.
    func controlTextDidChange(_ notification: Notification) {
        guard let control = notification.object as? NSTextField, control === projectField,
              let editor = control.currentEditor() as? NSTextView else { return }
        let typed = editor.string
        let grew = (typed as NSString).length > (typedProject as NSString).length
        typedProject = typed
        cycleIndex = nil
        guard grew, !editor.hasMarkedText(),
              editor.selectedRange().location == (typed as NSString).length,
              let rest = ProjectNames.completion(for: typed, in: projects()) else { return }
        showCompletion(rest, in: editor)
    }
}

extension MeetingStartPrompt: NSWindowDelegate {
    // Clicking anywhere else takes key away — treat as cancel, never as a
    // surprise recording start.
    func windowDidResignKey(_ notification: Notification) {
        dismiss()
    }
}
