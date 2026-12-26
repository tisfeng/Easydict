//
//  ThrottleGateTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/3/22.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

// MARK: - ThrottleGateTests

@Suite("Throttle Gate", .tags(.utilities, .unit))
struct ThrottleGateTests {
    // MARK: Internal

    @Test("Allows first call, suppresses within interval, and allows again after interval")
    func intervalGating() {
        let clock = TestClock()
        var gate = ThrottleGate(interval: 0.1, now: { clock.currentTime })

        clock.currentTime = 0.0
        #expect(gate.shouldAllow() == true)

        clock.currentTime = 0.05
        #expect(gate.shouldAllow() == false)

        clock.currentTime = 0.1
        #expect(gate.shouldAllow() == true)
    }

    @Test("Reset allows next call immediately and clears stale session state")
    func resetBehavior() {
        let clock = TestClock()
        var gate = ThrottleGate(interval: 0.1, now: { clock.currentTime })

        for baseTime in [0.0, 10.0] {
            clock.currentTime = baseTime
            #expect(gate.shouldAllow() == true)
            clock.currentTime = baseTime + 0.05
            #expect(gate.shouldAllow() == false)
            gate.reset()
            #expect(gate.shouldAllow() == true)
        }
    }

    // MARK: Private

    private final class TestClock {
        var currentTime: TimeInterval = 0
    }
}
