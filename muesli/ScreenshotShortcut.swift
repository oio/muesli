//
//  ScreenshotShortcut.swift
//  muesli
//
//  The global screenshot hotkey as a value: a virtual key code plus Carbon
//  modifier bits (what `RegisterEventHotKey` takes), with parsing from an
//  NSEvent, a display string and UserDefaults storage.
//

import AppKit
import Carbon

nonisolated struct ScreenshotShortcut: Codable, Equatable, Sendable {
    var keyCode: UInt32
    /// Carbon bits: cmdKey, shiftKey, optionKey, controlKey.
    var modifiers: UInt32

    /// ⇧⌘7. ⇧⌘3/4/5/6 belong to macOS.
    static let `default` = ScreenshotShortcut(keyCode: 26, modifiers: UInt32(cmdKey | shiftKey))

    private static let commandMask = UInt32(cmdKey | optionKey | controlKey)

    /// A global hotkey needs ⌘, ⌥ or ⌃: shift alone would swallow a letter
    /// the user types everywhere.
    var isValid: Bool { modifiers & Self.commandMask != 0 && Self.keyNames[keyCode] != nil }

    var displayString: String {
        var s = ""
        if modifiers & UInt32(controlKey) != 0 { s += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { s += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { s += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { s += "⌘" }
        return s + (Self.keyNames[keyCode] ?? "key \(keyCode)")
    }

    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var m: UInt32 = 0
        if flags.contains(.command) { m |= UInt32(cmdKey) }
        if flags.contains(.shift) { m |= UInt32(shiftKey) }
        if flags.contains(.option) { m |= UInt32(optionKey) }
        if flags.contains(.control) { m |= UInt32(controlKey) }
        return m
    }

    /// The shortcut a key press describes, or nil when it cannot be a global
    /// hotkey (no ⌘/⌥/⌃, or a key without a name).
    static func from(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> ScreenshotShortcut? {
        let s = ScreenshotShortcut(keyCode: UInt32(keyCode), modifiers: carbonModifiers(from: flags))
        return s.isValid ? s : nil
    }

    /// ANSI layout key names, F-keys and a few specials (virtual key codes).
    static let keyNames: [UInt32: String] = [
        0: "A", 11: "B", 8: "C", 2: "D", 14: "E", 3: "F", 5: "G", 4: "H", 34: "I", 38: "J",
        40: "K", 37: "L", 46: "M", 45: "N", 31: "O", 35: "P", 12: "Q", 15: "R", 1: "S",
        17: "T", 32: "U", 9: "V", 13: "W", 7: "X", 16: "Y", 6: "Z",
        29: "0", 18: "1", 19: "2", 20: "3", 21: "4", 23: "5", 22: "6", 26: "7", 28: "8", 25: "9",
        27: "-", 24: "=", 33: "[", 30: "]", 41: ";", 39: "'", 43: ",", 47: ".", 44: "/", 42: "\\", 50: "`",
        49: "Space", 36: "↩", 48: "⇥", 51: "⌫", 117: "⌦", 115: "↖", 119: "↘", 116: "⇞", 121: "⇟",
        123: "←", 124: "→", 125: "↓", 126: "↑",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8",
        101: "F9", 109: "F10", 103: "F11", 111: "F12",
    ]
}

/// Persists the shortcut. Storage is injected so tests use a throwaway suite.
nonisolated struct ScreenshotShortcutStore {
    static let key = "screenshotShortcut"
    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    /// The stored shortcut; the default when nothing (or garbage, or an
    /// invalid combination) is stored.
    func load() -> ScreenshotShortcut {
        guard let data = defaults.data(forKey: Self.key),
              let s = try? JSONDecoder().decode(ScreenshotShortcut.self, from: data),
              s.isValid else { return .default }
        return s
    }

    func save(_ shortcut: ScreenshotShortcut) {
        if let data = try? JSONEncoder().encode(shortcut) { defaults.set(data, forKey: Self.key) }
    }
}
