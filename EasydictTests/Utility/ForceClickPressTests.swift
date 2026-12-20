//
//  ForceClickPressTests.swift
//  EasydictTests
//

@testable import Easydict
import Testing

@Suite("Force click release", .tags(.utilities, .unit))
struct ForceClickPressTests {
    @Test("Only a successful force query suppresses normal selection", arguments: [true, false], [true, false])
    func releaseDuringQuery(translated: Bool, releaseFirst: Bool) {
        let press = ForceClickMonitor.Press()
        press.querying = true
        var fallbackCount = 0
        if releaseFirst {
            press.release { fallbackCount += 1 }
            #expect(fallbackCount == 0)
        }
        press.finish(translated: translated)
        if !releaseFirst {
            press.release { fallbackCount += 1 }
        }
        #expect(fallbackCount == (translated ? 0 : 1))
    }

    @Test("A rejected force gesture preserves normal selection")
    func rejectedGesture() {
        let press = ForceClickMonitor.Press()
        var released = false
        press.release { released = true }
        #expect(released)
    }
}
