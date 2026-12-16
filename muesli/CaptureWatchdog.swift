//
//  CaptureWatchdog.swift
//  muesli
//
//  Detects a dead capture source during a meeting. A healthy device delivers
//  buffers continuously — even pure silence produces samples — so a stretch
//  of drive-loop ticks with zero delivered samples means the device is gone
//  (unplugged headphones, Bluetooth drop), not that the room is quiet.
//  AVCaptureSession never migrates to a new default device on its own, so
//  the caller must rebuild the session on `.restart` and degrade the channel
//  on `.giveUp`.
//

import Foundation

nonisolated struct CaptureWatchdog {
    enum Action: Equatable {
        case none
        case restart
        case giveUp
    }

    /// ~2 s of the 250 ms drive loop with no samples at all.
    var starvedTicksBeforeRestart = 8
    var maxRestarts = 5

    private var starvedTicks = 0
    private var restarts = 0
    private var gaveUp = false

    /// Call once per drive tick with whether the source delivered any samples.
    mutating func observe(delivered: Bool) -> Action {
        if delivered {
            starvedTicks = 0
            restarts = 0
            gaveUp = false
            return .none
        }
        guard !gaveUp else { return .none }
        starvedTicks += 1
        guard starvedTicks >= starvedTicksBeforeRestart else { return .none }
        starvedTicks = 0
        restarts += 1
        if restarts > maxRestarts {
            gaveUp = true
            return .giveUp
        }
        return .restart
    }
}
