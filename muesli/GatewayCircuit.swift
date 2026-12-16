//
//  GatewayCircuit.swift
//  muesli
//
//  Decides how hard to try each meeting chunk. Chunks are transcribed one
//  after another, so while the gateway is down a full backoff per chunk
//  would pile up a backlog that outlives the meeting. After one chunk has
//  used up its retries the circuit opens: chunks are marked failed without
//  being sent until a cool-down passes, then one chunk probes with a single
//  try. Nothing is lost either way: failed chunks are retried from the
//  meeting WAV at finalize.
//

import Foundation

nonisolated struct GatewayCircuit: Sendable, Equatable {
    enum Decision: Equatable, Sendable {
        /// Healthy: send with the full retry policy.
        case send
        /// Was down, cool-down over: one try, no backoff.
        case probe
        /// Down and cooling: don't send, mark the chunk failed.
        case skip
    }

    var coolDown: TimeInterval = 30
    private(set) var downUntil: Date?
    /// 401 seen: stop sending until the user changes the key or URL.
    private(set) var unauthorized = false

    var isOpen: Bool { unauthorized || downUntil != nil }

    func decision(now: Date) -> Decision {
        if unauthorized { return .skip }
        guard let downUntil else { return .send }
        return now >= downUntil ? .probe : .skip
    }

    mutating func recordSuccess() {
        downUntil = nil
        unauthorized = false
    }

    mutating func recordFailure(_ error: GatewayError, now: Date) {
        switch error {
        case .unauthorized, .notConfigured:
            unauthorized = true
        case .rateLimited, .upstream, .transport:
            downUntil = now.addingTimeInterval(coolDown)
        case .tooLarge, .unsupportedAudio, .http, .badResponse:
            // About this one chunk, not about the gateway's health.
            break
        }
    }

    /// The user edited the key or URL, or a connection test passed.
    mutating func reset() {
        downUntil = nil
        unauthorized = false
    }
}
