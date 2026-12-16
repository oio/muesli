//
//  CaptureWatchdogTests.swift
//  muesliTests
//

import Testing
@testable import muesli

struct CaptureWatchdogTests {
    @Test func healthyDeliveryNeverTriggers() {
        var dog = CaptureWatchdog()
        for _ in 0..<100 {
            #expect(dog.observe(delivered: true) == .none)
        }
    }

    @Test func starvationTriggersRestartAfterThreshold() {
        var dog = CaptureWatchdog()
        for _ in 0..<7 {
            #expect(dog.observe(delivered: false) == .none)
        }
        #expect(dog.observe(delivered: false) == .restart)
    }

    @Test func deliveryResetsStarvationCounter() {
        var dog = CaptureWatchdog()
        for _ in 0..<7 { _ = dog.observe(delivered: false) }
        #expect(dog.observe(delivered: true) == .none)
        // Needs the full threshold again after recovery.
        for _ in 0..<7 {
            #expect(dog.observe(delivered: false) == .none)
        }
        #expect(dog.observe(delivered: false) == .restart)
    }

    @Test func recoveryAfterRestartResetsAttemptBudget() {
        var dog = CaptureWatchdog()
        // Two starvation cycles → two restarts, then buffers flow again.
        for _ in 0..<2 {
            for _ in 0..<7 { _ = dog.observe(delivered: false) }
            #expect(dog.observe(delivered: false) == .restart)
        }
        _ = dog.observe(delivered: true)
        // Budget restored: it takes five more failed cycles to give up.
        var restarts = 0
        var gaveUp = false
        for _ in 0..<60 {
            let action = dog.observe(delivered: false)
            if action == .restart { restarts += 1 }
            if action == .giveUp { gaveUp = true; break }
        }
        #expect(restarts == 5)
        #expect(gaveUp)
    }

    @Test func persistentStarvationGivesUpAfterMaxRestarts() {
        var dog = CaptureWatchdog()
        var restarts = 0
        var action = CaptureWatchdog.Action.none
        for _ in 0..<60 {
            action = dog.observe(delivered: false)
            if action == .restart { restarts += 1 }
            if action == .giveUp { break }
        }
        #expect(restarts == 5)
        #expect(action == .giveUp)
        // After giving up it stays quiet.
        #expect(dog.observe(delivered: false) == .none)
    }
}
