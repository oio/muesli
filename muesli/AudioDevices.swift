//
//  AudioDevices.swift
//  muesli
//
//  CoreAudio HAL wrapper: enumerate input devices, resolve UIDs ↔ device IDs,
//  query the current system default. Used by the Settings input picker and
//  by MicRecorder to pin a chosen device.
//

import CoreAudio
import Foundation

struct AudioInputDevice: Identifiable, Hashable, Sendable {
    let id: AudioDeviceID
    let uid: String
    let name: String
}

nonisolated enum AudioDevices {
    static func listInputs() -> [AudioInputDevice] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &addr, 0, nil, &size
        ) == noErr, size > 0 else { return [] }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr, 0, nil, &size, &ids
        ) == noErr else { return [] }

        return ids.compactMap { id in
            guard hasInputStreams(id) else { return nil }
            let name = stringProperty(id, kAudioObjectPropertyName) ?? "Unknown"
            guard name != SystemAudioTap.aggregateName else { return nil }
            let uid = stringProperty(id, kAudioDevicePropertyDeviceUID) ?? ""
            guard !uid.isEmpty else { return nil }
            return AudioInputDevice(id: id, uid: uid, name: name)
        }
    }

    static func defaultInputDeviceID() -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var id: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let s = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr, 0, nil, &size, &id
        )
        return (s == noErr && id != 0) ? id : nil
    }

    static func defaultInputUID() -> String? {
        guard let id = defaultInputDeviceID() else { return nil }
        return stringProperty(id, kAudioDevicePropertyDeviceUID)
    }

    /// Resolve a stable device UID (kAudioDevicePropertyDeviceUID) to a current
    /// AudioDeviceID. Returns nil if the device isn't currently connected.
    static func resolveUID(_ uid: String) -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID: AudioDeviceID = 0
        var outSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        var cfUID = uid as CFString
        let qualSize = UInt32(MemoryLayout<CFString>.size)
        let s = withUnsafeMutablePointer(to: &cfUID) { qualPtr -> OSStatus in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &addr, qualSize, qualPtr, &outSize, &deviceID
            )
        }
        return (s == noErr && deviceID != 0) ? deviceID : nil
    }

    static func name(for id: AudioDeviceID) -> String? {
        stringProperty(id, kAudioObjectPropertyName)
    }

    // MARK: - Internals

    private static func hasInputStreams(_ id: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        let s = AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size)
        return s == noErr && size > 0
    }

    private static func stringProperty(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfString: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let s = withUnsafeMutablePointer(to: &cfString) { ptr -> OSStatus in
            AudioObjectGetPropertyData(id, &addr, 0, nil, &size, ptr)
        }
        return s == noErr ? (cfString as String) : nil
    }
}

/// Observable wrapper around CoreAudio HAL property listeners. Refreshes the
/// device list and current default whenever the user connects/disconnects a
/// device or switches the system default in System Settings → Sound.
@MainActor
@Observable
final class AudioDevicesObserver {
    private(set) var inputs: [AudioInputDevice] = []
    private(set) var defaultUID: String? = nil

    init() {
        refresh()
        installListeners()
    }

    func refresh() {
        inputs = AudioDevices.listInputs()
        defaultUID = AudioDevices.defaultInputUID()
    }

    private func installListeners() {
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        var devices = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var defaultIn = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let queue = DispatchQueue.main
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &devices, queue, block)
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &defaultIn, queue, block)
    }
}
