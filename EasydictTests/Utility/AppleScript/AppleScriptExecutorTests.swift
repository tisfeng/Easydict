//
//  AppleScriptExecutorTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/4/12.
//

@testable import Easydict
import Foundation
import Testing

// MARK: - AppleScriptExecutorTests

/// Validates the preferred `NSAppleScript` backend with stable, permission-free scripts.
@Suite("AppleScript Executor", .serialized, .tags(.utilities, .unit))
struct AppleScriptExecutorTests {
    @Test("Runs AppleScript through NSAppleScript")
    func runsAppleScriptThroughNSAppleScript() async throws {
        let result = try await AppleScriptExecutor().run("return \"hello\"")
        #expect(result == "hello")
    }

    @Test("Maps NSAppleScript failures to QueryError")
    func mapsNSAppleScriptFailuresToQueryError() async {
        let script = "this is not valid AppleScript"
        do {
            _ = try await AppleScriptExecutor().run(script)
            Issue.record("Expected NSAppleScript execution to fail")
        } catch let error as QueryError {
            #expect(error.type == .appleScript)
            #expect(error.errorDataMessage == script)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("Returns timeout before delayed script finishes")
    func returnsTimeoutBeforeDelayedScriptFinishes() async {
        let clock = ContinuousClock()
        let start = clock.now
        let script = "delay 0.3\nreturn \"late\""
        do {
            _ = try await AppleScriptExecutor().run(script, timeout: 0.01)
            Issue.record("Expected AppleScript execution to time out")
        } catch let error as QueryError {
            #expect(error.type == .appleScript)
            #expect(error.message?.contains("timed out") == true)
            #expect(error.errorDataMessage == script)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
        #expect(start.duration(to: clock.now) < .milliseconds(200))
    }
}
