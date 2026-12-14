//
//  SystemUtilitiesTests.swift
//  EasydictSwiftTests
//
//  Created by tisfeng on 2025/7/3.
//  Copyright © 2025 izual. All rights reserved.
//

@testable import Easydict
import Testing

/// Tests for system utilities and macOS integrations
@Suite("System Utilities", .serialized, .tags(.system, .integration, .requiresLocalEnvironment))
struct SystemUtilitiesTests {
    // MARK: Internal

    @Test("Alert Volume Control")
    func testAlertVolume() async throws {
        let originalVolume = try await alertVolume()
        var restoreError: Error?
        do {
            let testVolume = originalVolume == 50 ? 40 : 50
            try await setAlertVolume(testVolume)
            let newVolume = try await alertVolume()
            #expect(newVolume == testVolume)
        } catch {
            restoreError = error
        }
        try await setAlertVolume(originalVolume)
        if let restoreError {
            throw restoreError
        }
    }

    // MARK: Private

    private func alertVolume() async throws -> Int {
        let script = "get alert volume of (get volume settings)"
        if let volumeString = try await AppleScriptTask.runAppleScript(script),
           let volume = Int(volumeString) {
            return volume
        }
        throw QueryError(type: .appleScript, message: "Failed to get alert volume")
    }

    private func setAlertVolume(_ volume: Int) async throws {
        try await AppleScriptTask.runAppleScript("set volume alert volume \(volume)")
    }
}
