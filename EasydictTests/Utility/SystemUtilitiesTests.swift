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
    @Test("Alert Volume Control")
    func testAlertVolume() async throws {
        let originalVolume = try await AppleScriptTask.alertVolume()
        var restoreError: Error?
        do {
            let testVolume = originalVolume == 50 ? 40 : 50
            try await AppleScriptTask.setAlertVolume(testVolume)
            let newVolume = try await AppleScriptTask.alertVolume()
            #expect(newVolume == testVolume)
        } catch {
            restoreError = error
        }
        try await AppleScriptTask.setAlertVolume(originalVolume)
        if let restoreError {
            throw restoreError
        }
    }
}
