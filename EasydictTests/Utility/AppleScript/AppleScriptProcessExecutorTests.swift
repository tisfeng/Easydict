//
//  AppleScriptProcessExecutorTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/4/12.
//

@testable import Easydict
import Foundation
import Testing

// MARK: - AppleScriptProcessExecutorTests

/// Validates the subprocess-backed AppleScript runner kept as an internal compatibility backend.
@Suite("AppleScript Process Executor", .tags(.utilities, .unit))
struct AppleScriptProcessExecutorTests {
    @Test("Runs AppleScript through osascript")
    func runsAppleScriptThroughOsaScript() async throws {
        let result = try await AppleScriptProcessExecutor(script: "return \"hello\"").run()
        #expect(result?.trimmingCharacters(in: .whitespacesAndNewlines) == "hello")
    }

    @Test("Maps osascript stderr to QueryError")
    func mapsOsaScriptStdErrToQueryError() async {
        let script = "this is not valid AppleScript"
        do {
            _ = try await AppleScriptProcessExecutor(script: script).run()
            Issue.record("Expected AppleScript subprocess execution to fail")
        } catch let error as QueryError {
            #expect(error.type == .appleScript)
            #expect(error.errorDataMessage == script)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }
}
