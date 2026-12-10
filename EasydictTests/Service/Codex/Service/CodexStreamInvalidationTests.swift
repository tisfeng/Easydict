//
//  CodexStreamInvalidationTests.swift
//  EasydictTests
//
//  Created by Alfred on 2026/09/07.
//

import Defaults
@testable import Easydict
import Foundation
import os
import Testing

// MARK: - CodexStreamInvalidationTests

/// Exercises the generation boundary shared by normal streams and Codex invalidation.
@MainActor
@Suite("Codex stream invalidation", .serialized)
struct CodexStreamInvalidationTests {
    // MARK: Internal

    @Test("cancellation clears loading whether a stream produced text or not", arguments: [false, true])
    func cancellationStopsLoadingWithAndWithoutFirstChunk(hadFirstChunk: Bool) async throws {
        let service = ControlledStreamService(), result = service.resetServiceResult()
        result.isLoading = true
        let consumer = Task { await drain(service.translateStream("first", from: .english, to: .simplifiedChinese)) }
        try await waitUntil { service.count >= 1 }
        if hadFirstChunk {
            service.yield("existing", index: 0); try await waitUntil { result.translatedText == "existing" }
        }
        service.finish(index: 0, throwing: CancellationError())
        await consumer.value
        #expect(result.isStreamFinished && !result.isLoading && result.error == nil)
        if hadFirstChunk { #expect(result.translatedText == "existing") }
    }

    @Test("stale query error, callback, and stop cannot pollute a newer query")
    func staleCallbackCannotPolluteNewQuery() async throws {
        let service = ControlledStreamService()
        service.resetServiceResult().isLoading = true
        let queuedConsumer = Task {
            await drain(service.translateStream("queued", from: .english, to: .simplifiedChinese))
        }
        try await waitUntil { service.count >= 1 }
        let resetResult = service.updateResultLock.withLock {
            service.finish(index: 0, throwing: URLError(.cannotConnectToHost))
            let current = service.resetServiceResult()
            current.translatedResults = ["current"]
            return current
        }
        await queuedConsumer.value
        service.updateResultLock.withLock {
            #expect(service.result === resetResult && service.result.translatedText == "current")
            #expect(service.result.error == nil && service.result.isStreamFinished)
        }

        let firstModel = queryModel("first"), secondModel = queryModel("second")
        var callbacks: [String] = []
        service.resetServiceResult().isLoading = true
        service.startQueryStream(firstModel) { result, _ in callbacks.append(result.translatedText ?? "") }
        try await waitUntil { service.count >= 2 }
        service.resetServiceResult().isLoading = true
        service.startQueryStream(secondModel) { result, _ in callbacks.append(result.translatedText ?? "") }
        try await waitUntil { service.count >= 3 }

        let secondGeneration = service.resultGeneration
        firstModel.stopServiceRequest(service.serviceTypeWithUniqueIdentifier())
        #expect(service.resultGeneration == secondGeneration)

        service.yield("stale", index: 1); service.finish(index: 1, throwing: URLError(.cannotConnectToHost))
        service.yield("current", index: 2); service.finish(index: 2)
        try await waitUntil {
            service.updateResultLock.withLock {
                service.result.translatedText == "current" && service.result.isStreamFinished
            }
        }
        service.updateResultLock.withLock {
            #expect(!callbacks.contains("stale") && service.result.error == nil)
        }
    }

    @Test("a producer created before reset cannot start a content request")
    func producerCreatedBeforeResetCannotStartContentRequest() async throws {
        let service = ControlledStreamService()
        let (firstStream, secondStream, secondResult) = service.updateResultLock.withLock {
            service.resetServiceResult().isLoading = true
            let first = service.startQueryStream(queryModel("first"))
            let result = service.resetServiceResult(); result.isLoading = true
            return (first, service.startQueryStream(queryModel("second")), result)
        }
        await drain(firstStream)
        let consumer = Task { await drain(secondStream) }
        try await waitUntil { service.count >= 1 }
        #expect(service.requestedTexts == ["second"])
        service.yield("current", index: 0); service.finish(index: 0)
        await consumer.value
        try await waitUntil { secondResult.translatedText == "current" && secondResult.isStreamFinished }
        #expect(service.result === secondResult && service.requestedTexts == ["second"])
    }

    @Test("QueryModel stop keeps received text and makes its active stream terminal")
    func queryModelStopPreservesReceivedTextAndFinishesActiveStream() async throws {
        let service = ControlledStreamService(), model = queryModel("first")
        let result = service.resetServiceResult(); result.isLoading = true
        let generation = service.resultGeneration
        service.startQueryStream(model) { _, _ in }
        try await waitUntil { service.count >= 1 }
        service.yield("existing", index: 0); try await waitUntil { result.translatedText == "existing" }

        model.stopServiceRequest(service.serviceTypeWithUniqueIdentifier())
        try await waitUntil { service.terminatedCount >= 1 }
        service.yield("late", index: 0); service.finish(index: 0)
        #expect(service.resultGeneration > generation && result.translatedText == "existing")
        #expect(result.isStreamFinished && !result.isLoading && result.error == nil)
    }

    @Test("invalid managed model fails before authentication and invalidates on mode switch")
    func invalidManagedModelRetainsRegistrationUntilConfigurationChanges() async throws {
        try await withManagedCodexService(model: "gpt-5.4-mini-untrusted-suffix") { service, modeKey in
            service.resetServiceResult()
            let generation = service.resultGeneration
            let error = await #expect(throws: QueryError.self) {
                for try await _ in service.contentStreamTranslate("Hello", from: .english, to: .simplifiedChinese) {}
            }
            #expect(error?.message == CodexServiceError.invalidModel.localizedDescription && service
                .resultGeneration == generation)
            service.cancelStream(); Defaults[modeKey] = .localCLI
            try await waitUntil { service.resultGeneration > generation }
        }
    }

    @Test(
        "account transitions report readable error without auto-resurrection",
        arguments: CodexAccountOperation.allCases
    )
    func accountTransitionReportsReadableManagedQueryError(operation: CodexAccountOperation) async throws {
        try await withManagedCodexService(model: CodexRuntime.defaultModel) { service, _ in
            let result = service.resetServiceResult(); result.isLoading = true
            CodexRequestCoordinator.shared.setAccountOperation(operation)
            var callbackError: Error?
            service.startQueryStream(queryModel("Hello")) { _, error in callbackError = error }

            let expected = CodexServiceError.operationInProgress(operation).localizedDescription
            try await waitUntil {
                result.isStreamFinished && result.error?.message == expected
                    && (callbackError as? QueryError)?.message == expected
            }
            CodexRequestCoordinator.shared.setAccountOperation(nil)
            let rejectedGeneration = service.resultGeneration
            await MainActor.run {}
            #expect(service.resultGeneration == rejectedGeneration && result.error?.message == expected)
        }
    }

    // MARK: Private

    private func withManagedCodexService(
        model: String,
        _ body: (CodexService, Defaults.Key<CodexAccessMode>) async throws -> ()
    ) async throws {
        let service = CodexService(); let uuid = UUID().uuidString; service.uuid = uuid
        let modeKey = CodexAccessMode.key(uuid: uuid), modelKey = CodexServiceConfig.modelKey(
            uuid: uuid,
            mode: .managed
        )
        Defaults[modeKey] = .managed; Defaults[modelKey] = model
        defer { service.cancelStream(); CodexRequestCoordinator.shared.setAccountOperation(nil); Defaults.reset(
            modeKey,
            modelKey
        ) }
        try await body(service, modeKey)
    }
}

// MARK: - ControlledStreamService

private final class ControlledStreamService: StreamService, @unchecked Sendable {
    // MARK: Lifecycle

    required init() { super.init() }

    // MARK: Internal

    var count: Int { state.withLock { $0.continuations.count } }
    var requestedTexts: [String] { state.withLock { $0.texts } }
    var terminatedCount: Int { state.withLock { $0.terminated } }

    override func serviceType() -> ServiceType { .codexCLI }
    override func name() -> String { "Controlled stream" }
    override func apiKeyRequirement() -> ServiceAPIKeyRequirement { .agentCLI }

    override func contentStreamTranslate(
        _ text: String,
        from: Language,
        to: Language
    )
        -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            continuation.onTermination = { [weak self] _ in self?.state.withLock { $0.terminated += 1 } }
            state.withLock { $0.texts.append(text); $0.continuations.append(continuation) }
        }
    }

    func yield(_ text: String, index: Int) { _ = state.withLock { $0.continuations[index] }.yield(text) }
    func finish(index: Int, throwing error: Error? = nil) {
        state.withLock { $0.continuations[index] }.finish(throwing: error)
    }

    // MARK: Private

    private let state = OSAllocatedUnfairLock(
        initialState: (
            continuations: [AsyncThrowingStream<String, Error>.Continuation](),
            texts: [String](),
            terminated: 0
        )
    )
}

@MainActor
private func queryModel(_ text: String) -> QueryModel {
    let model = QueryModel(); model.inputText = text
    model.userSourceLanguage = .english; model.userTargetLanguage = .simplifiedChinese
    return model
}

private func drain(_ stream: AsyncThrowingStream<QueryResult, Error>) async { do { for try await _ in
        stream {}
} catch {} }
