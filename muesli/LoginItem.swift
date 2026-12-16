//
//  LoginItem.swift
//  muesli
//
//  Thin wrapper over SMAppService.mainApp for "Launch at Login". The OS itself
//  is the source of truth (status persists across launches), so there's nothing
//  to store in UserDefaults — we just read/flip the service status.
//

import ServiceManagement
import os

enum LoginItem {
    private static let log = Logger(subsystem: "studio.oio.muesli", category: "LoginItem")

    /// Whether muesli is currently registered to launch at login.
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    /// Flip the registration. Returns the new enabled state. Errors are logged
    /// and surfaced to the HUD; on failure the previous state is unchanged.
    @discardableResult
    static func toggle() -> Bool {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
                log.info("Unregistered login item")
                return false
            } else {
                try service.register()
                log.info("Registered login item")
                return true
            }
        } catch {
            log.error("Login item toggle failed: \(error.localizedDescription, privacy: .public)")
            // .requiresApproval surfaces when the user disabled the item in System
            // Settings; everything else is an unexpected failure.
            if service.status == .requiresApproval {
                HUD.shared.show("approve muesli in Login Items")
                SMAppService.openSystemSettingsLoginItems()
            } else {
                HUD.shared.show("launch-at-login failed")
            }
            return service.status == .enabled
        }
    }
}
