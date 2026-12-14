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

/// Validates `AppleScriptTask.runAppleScript` with stable, permission-free scripts.
@Suite("AppleScript Executor", .serialized, .tags(.utilities, .unit))
struct AppleScriptExecutorTests {
    @Test("Runs AppleScript through NSAppleScript")
    func runsAppleScriptThroughNSAppleScript() async throws {
        let result = try await AppleScriptTask.runAppleScript("return \"hello\"")
        #expect(result == "hello")
    }

    @Test("Reuses compiled AppleScript when caching is enabled")
    func reusesCompiledAppleScriptWhenCachingEnabled() async throws {
        let script = "return \"cached-hello\""
        let first = try await AppleScriptTask.runAppleScript(script, cacheCompiled: true)
        let second = try await AppleScriptTask.runAppleScript(script, cacheCompiled: true)
        #expect(first == "cached-hello")
        #expect(second == "cached-hello")
    }

    @Test("Maps NSAppleScript failures to QueryError")
    func mapsNSAppleScriptFailuresToQueryError() async {
        let script = "this is not valid AppleScript"
        do {
            _ = try await AppleScriptTask.runAppleScript(script)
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
            _ = try await AppleScriptTask.runAppleScript(script, timeout: 0.01)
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

    @Test("Skips queued script that expires before starting")
    func skipsQueuedScriptThatExpiresBeforeStarting() async throws {
        let markerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("easydict-applescript-expired-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: markerURL) }

        let blocker = Task {
            try await AppleScriptTask.runAppleScript("delay 0.25\nreturn \"done\"", timeout: 2)
        }

        // Give the blocker a moment to claim the serial queue.
        try await Task.sleep(for: .milliseconds(40))

        let expiredScript = """
        do shell script "echo ran > " & quoted form of "\(markerURL.path)"
        return "unexpected"
        """
        do {
            _ = try await AppleScriptTask.runAppleScript(expiredScript, timeout: 0.05)
            Issue.record("Expected queued AppleScript to time out")
        } catch let error as QueryError {
            #expect(error.type == .appleScript)
            #expect(error.message?.contains("timed out") == true)
        }

        _ = try await blocker.value
        // Drain one more script on the serial queue to ensure the skipped item already passed.
        let followUp = try await AppleScriptTask.runAppleScript("return \"ok\"", timeout: 2)
        #expect(followUp == "ok")
        #expect(!FileManager.default.fileExists(atPath: markerURL.path))
    }
}
