//
//  ShortcutRecorder.swift
//  muesli
//
//  A small shortcut recorder for Settings: click, press the new combination.
//  Esc cancels. A combination needs ⌘, ⌥ or ⌃.
//

import AppKit
import SwiftUI

struct ShortcutRecorder: View {
    @Binding var shortcut: ScreenshotShortcut
    @State private var recording = false
    @State private var hint: String?
    @State private var monitor: Any?

    var body: some View {
        HStack(spacing: 8) {
            Button(recording ? "Press shortcut…" : shortcut.displayString) {
                recording ? stop() : start()
            }
            .frame(minWidth: 110)
            if let hint { Text(hint).font(.footnote).foregroundStyle(.secondary) }
            if shortcut != .default && !recording {
                Button("Reset") { shortcut = .default }
            }
        }
        .onDisappear { stop() }
    }

    private func start() {
        recording = true
        hint = "needs ⌘, ⌥ or ⌃"
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { stop(); return nil }   // Esc
            if let s = ScreenshotShortcut.from(keyCode: event.keyCode, flags: event.modifierFlags) {
                shortcut = s
                stop()
            }
            return nil   // swallow keys while recording
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = false
        hint = nil
    }
}
