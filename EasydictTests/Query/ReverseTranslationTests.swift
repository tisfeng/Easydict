//
//  ReverseTranslationTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/9/5.
//

import AppKit
@testable import Easydict
import Testing

@MainActor
@Suite("Reverse Translation", .serialized, .tags(.unit))
struct ReverseTranslationTests {
    // MARK: Internal

    @Test("The displayed direction survives automatic source detection and changes in other windows", arguments: [
        (TranslationLanguage.auto, TranslationLanguage.simplifiedChinese), (.english, .french), (.japanese, .auto),
    ])
    func completed(source: TranslationLanguage, target: TranslationLanguage) throws {
        let model = QueryModel()
        model.inputText = "こんにちは"
        model.userSourceLanguage = source
        model.userTargetLanguage = target
        let result = translation(for: model)
        result.isStreamFinished = true
        let reverse = try #require(ReverseTranslation(model: model, result: result, streaming: true))
        #expect(reverse.source == .simplifiedChinese && reverse.target == .japanese)
        #expect(reverse.input == "你好" && !reverse.keepsAutomaticSelection)
    }

    @Test("Automatic selectors requery completed output without changing language preferences")
    func automatic() throws {
        let model = QueryModel()
        model.inputText = "こんにちは"
        let reverse = try #require(ReverseTranslation(model: model, result: translation(for: model), streaming: false))
        #expect(reverse.keepsAutomaticSelection && reverse.input == "你好")
    }

    @Test("Unavailable output only swaps distinct selectors", arguments: [
        "missing", "empty", "whitespace", "loading", "streaming", "error", "stale",
    ])
    func unavailable(state: String) throws {
        let model = QueryModel()
        model.inputText = "こんにちは"
        let result = translation(for: model)
        switch state {
        case "empty": result.translatedResults = []
        case "whitespace": result.translatedResults = [" \n\t "]
        case "loading": result.isLoading = true
        case "streaming": result.isStreamFinished = false
        case "error": result.error = QueryError(type: .api)
        case "stale": result.queryText = "a different query"
        default: break
        }
        let current = state == "missing" ? nil : result
        let streaming = state == "streaming"
        #expect(ReverseTranslation(model: model, result: current, streaming: streaming) == nil)
        model.userTargetLanguage = .simplifiedChinese
        let swap = try #require(ReverseTranslation(model: model, result: current, streaming: streaming))
        #expect(swap.source == .simplifiedChinese && swap.target == .auto && swap.input == nil)
    }

    @Test("Invalid translation direction preserves the original input", arguments: [
        (TranslationLanguage.english, TranslationLanguage.english), (.auto, .english), (.english, .auto),
    ])
    func invalidDirection(from: TranslationLanguage, to: TranslationLanguage) throws {
        let model = QueryModel()
        model.inputText = "こんにちは"
        model.userTargetLanguage = .simplifiedChinese
        let result = translation(for: model)
        result.from = from
        result.to = to
        let swap = try #require(ReverseTranslation(model: model, result: result, streaming: false))
        #expect(swap.source == .simplifiedChinese && swap.target == .auto && swap.input == nil)
    }

    @Test("QuerySession.reverse updates model input, clears OCR image, and swaps preferences")
    func sessionReverseClearsOCRState() {
        let config = AppConfiguration.shared
        let savedFrom = config.fromLanguage
        let savedTo = config.toLanguage
        let savedRecords = config.enableQueryRecords
        config.enableQueryRecords = false
        defer {
            config.fromLanguage = savedFrom
            config.toLanguage = savedTo
            config.enableQueryRecords = savedRecords
        }

        let service = StubReverseService()
        let session = QuerySession(windowType: .none, services: [service])
        let model = session.model
        model.inputText = "こんにちは"
        model.actionType = .ocrQuery
        model.ocrImage = NSImage(size: NSSize(width: 10, height: 10))
        model.userSourceLanguage = .japanese
        model.userTargetLanguage = .simplifiedChinese
        session.results.run()
        session.model.stopAllService()
        let row = session.results.rows[0]
        row.result.error = nil
        row.result.queryText = model.queryText
        row.result.from = .japanese
        row.result.to = .simplifiedChinese
        row.result.translatedResults = ["你好"]
        row.result.isLoading = false

        session.reverse()

        #expect(model.inputText == "你好")
        #expect(model.actionType == .inputQuery)
        #expect(model.ocrImage == nil)
        #expect(model.userSourceLanguage == .simplifiedChinese)
        #expect(model.userTargetLanguage == .japanese)
        #expect(config.fromLanguage == .simplifiedChinese)
        #expect(config.toLanguage == .japanese)
    }

    // MARK: Private

    private final class StubReverseService: QueryService {
        override var enabled: Bool {
            get { true }
            set {}
        }

        override var enabledQuery: Bool {
            get { true }
            set {}
        }

        override var enabledAutoQuery: Bool {
            get { true }
            set {}
        }

        override var languageCodes: [TranslationLanguage: String] {
            [.japanese: "ja", .simplifiedChinese: "zh"]
        }

        override func supportedQueryType() -> QueryTextType { .translation }
        override func serviceType() -> ServiceType { .apple }
        override func name() -> String { "Stub" }
        override func translate(
            _ text: String,
            from: TranslationLanguage,
            to: TranslationLanguage
        ) async throws
            -> QueryResult {
            let result = QueryResult()
            result.queryText = text
            result.from = from
            result.to = to
            result.translatedResults = [text]
            return result
        }
    }

    private func translation(for model: QueryModel) -> QueryResult {
        let result = QueryResult()
        result.queryText = model.queryText
        result.from = .japanese
        result.to = .simplifiedChinese
        result.translatedResults = ["你好"]
        return result
    }
}
