//
//  StreamService+AsyncStream.swift
//  Easydict
//
//  Created by tisfeng on 2025/1/18.
//  Copyright © 2025 izual. All rights reserved.
//

import Foundation
import OpenAI

// MARK: - Stream Translate

extension StreamService {
    /// Resolves the query mode from the requested mode, text, and source language.
    func queryType(text: String, from: TranslationLanguage, to: TranslationLanguage) -> QueryTextType {
        if !queryType.isEmpty {
            return queryType
        }

        let supportedTypes = supportedQueryType()
        if supportedTypes.contains(.dictionary), text.shouldQueryDictionary(
            withLanguage: from,
            maxWordCount: 2
        ) {
            return .dictionary
        }
        if supportedTypes.contains(.sentence), from == .english,
           text.shouldQuerySentence(withLanguage: from) {
            return .sentence
        }
        return .translation
    }

    func chatStreamTranslate(
        _ text: String,
        from: TranslationLanguage,
        to: TranslationLanguage
    )
        -> AsyncThrowingStream<ChatStreamResult, Error> {
        let contentStream = contentStreamTranslate(text, from: from, to: to)
        return contentStreamToChatStream(contentStream)
    }

    /// Stream translate text, return EZQueryResult stream.
    /// - Note: This func does not throttle result.
    func streamTranslate(
        text: String,
        from: TranslationLanguage,
        to: TranslationLanguage,
        targetResult: QueryResult,
        targetGeneration: UInt
    )
        -> AsyncThrowingStream<QueryResult, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var resultText = ""
                let queryType = queryType(text: text, from: from, to: to)

                do {
                    let contentStream = try updateResultLock.withLock {
                        try Task.checkCancellation()
                        guard targetGeneration == resultGeneration else { throw CancellationError() }
                        targetResult.isStreamFinished = false
                        // Runner creation can replace an existing request. Keep it
                        // atomic with reset/stop rather than checking then unlocking.
                        return contentStreamTranslate(text, from: from, to: to)
                    }
                    for try await content in contentStream {
                        try Task.checkCancellation()

                        resultText += content
                        updateResultText(
                            resultText,
                            queryType: queryType,
                            error: nil,
                            targetResult: targetResult,
                            targetGeneration: targetGeneration
                        ) { result in
                            continuation.yield(result)
                        }
                    }

                    resultText = getFinalResultText(resultText)
                    // Pass markStreamFinished: true so that isStreamFinished is set atomically
                    // with the translatedResults update inside the lock. Setting it outside the
                    // lock first would allow a concurrent throttle delivery of an earlier
                    // snapshot to overwrite the final value before the lock is re-acquired.
                    updateResultText(
                        resultText,
                        queryType: queryType,
                        error: nil,
                        markStreamFinished: true,
                        targetResult: targetResult,
                        targetGeneration: targetGeneration
                    ) { result in
                        continuation.yield(result)
                    }
                } catch is CancellationError {
                    // User canceled the request; still emit a terminal state so UI can stop loading.
                    let isActiveStream = updateResultLock.withLock {
                        // Only the currently active stream should clear loading state.
                        let isActiveStream = targetGeneration == resultGeneration
                        if isActiveStream {
                            targetResult.isStreamFinished = true
                            targetResult.isLoading = false
                            targetResult.error = nil
                        }
                        return isActiveStream
                    }

                    guard isActiveStream else {
                        continuation.finish()
                        return
                    }
                    if !resultText.isEmpty {
                        updateResultText(
                            resultText,
                            queryType: queryType,
                            error: nil,
                            targetResult: targetResult,
                            targetGeneration: targetGeneration
                        ) { result in
                            continuation.yield(result)
                        }
                        continuation.finish()
                    } else {
                        // The outer pipeline only forwards results with translated text, so an
                        // empty terminal result would be dropped before UI consumers see it.
                        continuation.finish(throwing: CancellationError())
                    }
                    return
                } catch {
                    // Handle the error and notify the user.
                    // error != nil causes updateResultText to set isStreamFinished = true
                    // inside the lock, so no separate outside-lock assignment is needed.
                    updateResultText(
                        resultText,
                        queryType: queryType,
                        error: error,
                        targetResult: targetResult,
                        targetGeneration: targetGeneration
                    ) { result in
                        continuation.yield(result)
                    }
                    updateResultLock.withLock {
                        continuation.finish(throwing: targetGeneration == resultGeneration ? error : nil)
                    }
                    return
                }

                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Convert AsyncThrowingStream<String, Error> to AsyncThrowingStream<ChatStreamResult, Error>
    func contentStreamToChatStream(
        _ contentStream: AsyncThrowingStream<String, Error>
    )
        -> AsyncThrowingStream<ChatStreamResult, Error> {
        AsyncThrowingStream<ChatStreamResult, Error> { continuation in
            let task = Task {
                do {
                    for try await content in contentStream {
                        let chatStreamResult = try ChatStreamResult.create(
                            content: content,
                            model: model
                        )
                        continuation.yield(chatStreamResult)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Finish or fail only the result that started this stream.
    func throttledResults(
        from textStream: AsyncThrowingStream<String, Error>,
        activeResult: QueryResult,
        activeGeneration: UInt
    )
        -> AsyncThrowingStream<QueryResult, Error> {
        AsyncThrowingStream { [weak self] continuation in
            let task = Task {
                guard let self else {
                    continuation.finish()
                    return
                }

                var didYieldError = false

                do {
                    try await self.throttleUpdateResultText(
                        textStream,
                        queryType: self.supportedQueryType(),
                        error: nil,
                        targetResult: activeResult,
                        targetGeneration: activeGeneration
                    ) { result in
                        if result.error != nil {
                            didYieldError = true
                        }
                        continuation.yield(result)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    self.updateResultLock.withLock {
                        guard self.resultGeneration == activeGeneration else { return }
                        activeResult.isStreamFinished = true
                        activeResult.isLoading = false
                        activeResult.error = nil
                        continuation.yield(activeResult)
                    }
                    continuation.finish()
                } catch {
                    self.updateResultLock.withLock {
                        guard self.resultGeneration == activeGeneration else {
                            continuation.finish()
                            return
                        }
                        if !didYieldError {
                            if activeResult.error == nil {
                                activeResult.error = QueryError.queryError(from: error)
                            }
                            continuation.yield(activeResult)
                        }
                        continuation.finish(throwing: error)
                    }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Convert AsyncThrowingStream<QueryResult> to AsyncThrowingStream<String, Error>
    func queryResultStreamToTextStream(
        _ queryResultStream: AsyncThrowingStream<QueryResult, Error>
    )
        -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream<String, Error> { continuation in
            let task = Task {
                do {
                    for try await queryResult in queryResultStream {
                        if let error = queryResult.error {
                            throw error
                        }
                        if let translatedText = queryResult.translatedText {
                            continuation.yield(translatedText)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

extension ChatStreamResult {
    static func create(content: String, model: String) throws -> ChatStreamResult {
        let payload = OpenAIChatStreamChunkPayload(content: content, model: model)
        let data = try JSONEncoder().encode(payload)
        return try JSONDecoder().decode(ChatStreamResult.self, from: data)
    }

    var content: String? {
        choices.first?.delta.content
    }
}

// MARK: - OpenAIChatStreamChunkPayload

/// Encodes a text-only chunk that can be decoded by the upstream SDK result type.
private struct OpenAIChatStreamChunkPayload: Encodable {
    // MARK: Lifecycle

    init(content: String, model: String) {
        self.id = "chatcmpl-\(UUID().uuidString)"
        self.created = TimeInterval(Int(Date().timeIntervalSince1970))
        self.model = model
        self.choices = [.init(content: content)]
    }

    // MARK: Internal

    struct Choice: Encodable {
        // MARK: Lifecycle

        init(content: String) {
            self.delta = .init(content: content)
        }

        // MARK: Internal

        let index = 0
        let delta: Delta
    }

    struct Delta: Encodable {
        let content: String
    }

    let id: String
    let object = "chat.completion.chunk"
    let created: TimeInterval
    let model: String
    let choices: [Choice]
}
