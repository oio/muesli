//
//  HotKeyManager.swift
//  muesli
//
//  One global hotkey through Carbon `RegisterEventHotKey`, which needs no
//  Accessibility permission. (Adapted from ora's two-key version.)
//

import AppKit
import Carbon
import os

@MainActor
final class HotKeyManager {
    /// The C event handler cannot capture, so it finds the manager here.
    static weak var shared: HotKeyManager?

    private let log = Logger(subsystem: "studio.oio.muesli", category: "HotKey")
    private let onPress: () -> Void
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var pressed = false

    private static let signature: OSType = 0x6D75655F   // 'mue_'

    init(onPress: @escaping () -> Void) {
        self.onPress = onPress
        HotKeyManager.shared = self
    }

    /// (Re)register `shortcut`. Returns nil on success, else a message for
    /// Settings. A failure leaves nothing registered.
    @discardableResult
    func register(_ shortcut: ScreenshotShortcut) -> String? {
        unregister()
        installHandlerIfNeeded()
        let id = EventHotKeyID(signature: Self.signature, id: 1)
        let err = RegisterEventHotKey(shortcut.keyCode, shortcut.modifiers, id,
                                      GetApplicationEventTarget(), 0, &ref)
        if err == noErr {
            log.info("Registered \(shortcut.displayString, privacy: .public)")
            return nil
        }
        ref = nil
        log.error("RegisterEventHotKey failed (err=\(err))")
        return Self.message(for: err, shortcut: shortcut)
    }

    func unregister() {
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
        pressed = false
    }

    static func message(for status: OSStatus, shortcut: ScreenshotShortcut) -> String {
        if status == OSStatus(eventHotKeyExistsErr) {
            return "\(shortcut.displayString) is already used by another app or macOS. Pick a different shortcut."
        }
        return "Could not register \(shortcut.displayString) (error \(status)). Pick a different shortcut."
    }

    private func installHandlerIfNeeded() {
        guard handler == nil else { return }
        var specs = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        var handlerRef: EventHandlerRef?
        InstallEventHandler(GetEventDispatcherTarget(), { _, evt, _ in
            guard let evt else { return noErr }
            let isDown = GetEventKind(evt) == UInt32(kEventHotKeyPressed)
            DispatchQueue.main.async {
                if isDown { HotKeyManager.shared?.didPress() } else { HotKeyManager.shared?.pressed = false }
            }
            return noErr
        }, 2, &specs, nil, &handlerRef)
        handler = handlerRef
    }

    private func didPress() {
        // Carbon repeats the press while the keys are held: fire once.
        guard !pressed else { return }
        pressed = true
        onPress()
    }
}
