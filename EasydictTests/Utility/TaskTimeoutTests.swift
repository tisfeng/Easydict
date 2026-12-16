//
//  TaskTimeoutTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/4/12.
//

@testable import Easydict
import Foundation
import Testing

// MARK: - TaskTimeoutTests

@Suite("Task Timeout", .tags(.utilities, .unit))
struct TaskTimeoutTests {
    // MARK: Internal

    @Test("Returns operation result before timeout")
    func returnsOperationResultBeforeTimeout() async throws {
        let result = try await Task.withTimeout(seconds: 1) {
            try await Task.sleepThrowing(seconds: 0.01)
            return "done"
        }
        #expect(result == "done")
    }

    @Test("Throws timeout error when timeout elapses first")
    func throwsTimeoutErrorWhenTimeoutElapsesFirst() async {
        await #expect(throws: TaskTimeoutError.self) {
            try await Task.withTimeout(seconds: 0.01) {
                try await Task.sleepThrowing(seconds: 1)
                return "late"
            }
        }
    }

    @Test("Propagates operation error without wrapping")
    func propagatesOperationErrorWithoutWrapping() async {
        await #expect(throws: SampleError.self) {
            try await Task.withTimeout(seconds: 1) {
                throw SampleError.failed
            }
        }
    }

    @Test("Returns after timeout without waiting for blocking work")
    func returnsAfterTimeoutWithoutWaitingForBlockingWork() async {
        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: TaskTimeoutError.self) {
            try await Task.withTimeout(seconds: 0.01) {
                usleep(300_000)
                return "late"
            }
        }
        #expect(start.duration(to: clock.now) < .milliseconds(200))
    }

    @Test("Throws timeout immediately when duration is non-positive", arguments: [0.0, -1.0])
    func throwsTimeoutImmediatelyWhenDurationIsNonPositive(seconds: TimeInterval) async {
        await #expect(throws: TaskTimeoutError.self) {
            try await Task.withTimeout(seconds: seconds) { "done" }
        }
    }

    // MARK: Private

    private enum SampleError: Error { case failed }
}
