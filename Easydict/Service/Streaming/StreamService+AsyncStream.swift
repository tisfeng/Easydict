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
        if from == .japanese {
            let input = text.tryRemovingQuotes
            if input.isJapaneseWord {
                return supportedTypes.contains(.dictionary) ? .dictionary : .translation
            }
            if supportedTypes.contains(.sentence),
               input.isJapaneseSentenceLike || input.shouldQuerySentence(withLanguage: from) {
                return .sentence
            }
            return .translation
        }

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

    /// Accumulate every delta locally. Only published snapshots mutate the shared result.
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
                var accumulated = ""
                let mode = queryType(text: text, from: from, to: to)
                let interval = Duration.seconds(streamUpdateInterval)
                var nextUpdate = ContinuousClock.now

                func publish(finished: Bool, error: Error? = nil) {
                    updateResultLock.withLock {
                        guard targetGeneration == resultGeneration, result === targetResult else {
                            continuation.finish()
                            return
                        }
                        updateResultText(
                            accumulated, queryType: mode, result: targetResult, finished: finished, error: error
                        )
                        // Hidden prefixes must not delay the first visible text.
                        guard finished || targetResult.translatedResults != nil else { return }
                        continuation.yield(targetResult)
                        if finished {
                            continuation.finish(throwing: targetResult.error)
                        } else {
                            nextUpdate = ContinuousClock.now + interval
                        }
                    }
                }

                do {
                    let contentStream = try updateResultLock.withLock {
                        try Task.checkCancellation()
                        guard targetGeneration == resultGeneration, result === targetResult else {
                            throw CancellationError()
                        }
                        targetResult.isStreamFinished = false
                        // Starting a runner can replace an existing request. Serialize it with reset and stop.
                        return contentStreamTranslate(text, from: from, to: to)
                    }
                    for try await content in contentStream {
                        try Task.checkCancellation()
                        guard !content.isEmpty else { continue }
                        accumulated += content
                        if ContinuousClock.now >= nextUpdate { publish(finished: false) }
                    }
                    try Task.checkCancellation()
                    publish(finished: true)
                } catch {
                    publish(finished: true, error: error)
                }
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
