//
//  OpenAIStreamTaskControlTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/9/8.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

/// Tests the task lifecycle that bridges Easydict cancellation to the stream consumer.
@Suite("OpenAI Stream Task Control", .tags(.unit))
struct OpenAIStreamTaskControlTests {
    // MARK: Internal

    @Test("Cancellation before installation cancels the later task")
    func cancellationBeforeInstallCancelsLaterTask() {
        let control = OpenAIStreamTaskControl(), identifier = UUID()
        control.begin(identifier: identifier)
        control.cancel(identifier: identifier)
        let task = waitingTask()
        control.install(task, identifier: identifier)
        #expect(task.isCancelled)
    }

    @Test("Beginning a replacement request cancels the active task")
    func beginningReplacementRequestCancelsActiveTask() {
        let control = OpenAIStreamTaskControl(), firstId = UUID()
        control.begin(identifier: firstId)
        let firstTask = waitingTask()
        control.install(firstTask, identifier: firstId)
        control.begin(identifier: UUID())
        defer { control.cancel() }
        #expect(firstTask.isCancelled)
    }

    @Test("Finishing a stale request preserves cancellation of the active task")
    func finishingStaleRequestPreservesActiveTaskCancellation() {
        let control = OpenAIStreamTaskControl(), staleId = UUID(), activeId = UUID()
        control.begin(identifier: staleId)
        control.install(waitingTask(), identifier: staleId)
        control.begin(identifier: activeId)
        let activeTask = waitingTask()
        control.install(activeTask, identifier: activeId)

        control.finish(identifier: staleId)
        #expect(!activeTask.isCancelled)
        control.cancel()
        #expect(activeTask.isCancelled)
    }

    // MARK: Private

    private func waitingTask() -> Task<(), Never> {
        Task { try? await Task.sleep(nanoseconds: .max) }
    }
}
