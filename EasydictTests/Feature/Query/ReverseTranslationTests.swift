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
@Suite("Reverse Translation", .tags(.unit))
struct ReverseTranslationTests {
    // MARK: Internal

    @Test("The displayed direction survives automatic source detection and changes in other windows", arguments: [
        (Language.auto, Language.simplifiedChinese), (.english, .french), (.japanese, .auto),
    ])
    func completed(source: Language, target: Language) throws {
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
        (Language.english, Language.english), (.auto, .english), (.english, .auto),
    ])
    func invalidDirection(from: Language, to: Language) throws {
        let model = QueryModel()
        model.inputText = "こんにちは"
        model.userTargetLanguage = .simplifiedChinese
        let result = translation(for: model)
        result.from = from
        result.to = to
        let swap = try #require(ReverseTranslation(model: model, result: result, streaming: false))
        #expect(swap.source == .simplifiedChinese && swap.target == .auto && swap.input == nil)
    }

    @Test("Expanding an existing result preserves the rendered text views")
    func resultExpansionPreservesContent() throws {
        let cellType = try #require(NSClassFromString("EZResultView") as? NSView.Type)
        let cell = cellType.init(frame: NSRect(x: 0, y: 0, width: 504, height: 300))
        let service = AppleService(), result = QueryResult()
        service.result = result
        result.translatedResults = ["A long translation.\n译文内容应保持原样。"]
        result.isShowing = true
        cell.setValue(service, forKey: "service")
        cell.setValue(result, forKey: "result")
        let body = try #require(cell.value(forKey: "wordResultView") as? NSView)
        let views = body.subviews.map(ObjectIdentifier.init)
        let expandedHeight = result.viewHeight
        #expect(expandedHeight > 30 && !views.isEmpty)

        result.isShowing = false
        cell.perform(NSSelectorFromString("updateExpandedState"))
        #expect(result.viewHeight == 30 && body.subviews.map(ObjectIdentifier.init) == views)

        result.isShowing = true
        cell.perform(NSSelectorFromString("updateExpandedState"))
        #expect(result.viewHeight == expandedHeight && body.subviews.map(ObjectIdentifier.init) == views)

        result.translatedResults = ["Updated output."]
        cell.setValue(result, forKey: "result")
        let renderedTexts = body.subviews.compactMap { ($0 as? NSTextView)?.string }
        #expect(renderedTexts.contains("Updated output."))
    }

    // MARK: Private

    private func translation(for model: QueryModel) -> QueryResult {
        let result = QueryResult()
        result.queryText = model.queryText
        result.from = .japanese
        result.to = .simplifiedChinese
        result.translatedResults = ["你好"]
        return result
    }
}
