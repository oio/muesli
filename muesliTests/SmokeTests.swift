//
//  SmokeTests.swift
//  muesliTests
//

import Testing
@testable import muesli

struct SmokeTests {
    @Test func testTargetSeesAppModule() {
        #expect(MeetingChannel.mic.label == "You")
        #expect(MeetingChannel.system.wavChannel == 1)
    }
}
