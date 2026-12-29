//
//  QueryPlanTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Defaults
@testable import Easydict
import Foundation
import Testing

// MARK: - QueryPlanTests

@MainActor
@Suite("Query service selection", .serialized, .tags(.unit))
struct QueryPlanTests {
    @Test("The combined result keeps its slot and does not trigger a second translation")
    func reuse() {
        let session = QuerySession(windowType: .none, services: [AppleService(), GoogleService()])
        let rows = session.results.rows
        for row in rows {
            let plan = QueryPlan(rows: rows, reusing: row.service)
            #expect(plan.first === rows[0])
            #expect(plan.reused === row)
            #expect(plan.requests.count == 1 && plan.requests.first !== row)
        }
    }

    @Test("A dictionary opened before the final OCR source runs once without replacing the automatic result")
    func manualExpansion() throws {
        let key = "IntelligentQueryMode-window\(QueryWindowType.none.rawValue)"
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: key)
        defaults.set(true, forKey: key)
        defer { defaults.set(saved, forKey: key) }
        let model = QueryModel()
        model.inputText = "Das ist ein vollständiger Satz."
        model.userSourceLanguage = .german
        let services: [QueryService] = [AppleDictionaryService(), AppleService()]
        let rows = services.map { service in
            service.windowType = .none
            service.queryModel = model
            return ResultRowState(service: service, onlyService: false)
        }
        let manual = rows[0]
        let combined = rows[1]
        try #require(!manual.service.enabledAutoQuery && combined.service.enabledAutoQuery)
        manual.toggle()
        let plan = QueryPlan(rows: rows, reusing: combined.service)
        #expect(plan.first === combined)
        #expect(plan.requests.count == 1 && plan.requests.first === manual)
        manual.toggle()
        #expect(QueryPlan(rows: rows, reusing: combined.service).requests.isEmpty)
    }

    @Test("Changing inputText does not carry over a previous word's manual language override")
    func manualLanguageOverrideDoesNotLeakToNextQuery() {
        let model = QueryModel()
        let config = AppConfiguration.shared
        let previous = config.replaceNewlineWithSpace
        defer { config.replaceNewlineWithSpace = previous }
        config.replaceNewlineWithSpace = true
        model.inputText = "bonjour\nParis"
        #expect(model.queryText != model.inputText)
        model.rememberSourceLanguage(.french)
        model.detectedLanguage = .french
        #expect(!model.needDetectLanguage)

        model.inputText = "你好"
        #expect(model.queryText == "你好")
        #expect(model.needDetectLanguage)

        model.inputText = "bonjour\nParis"
        #expect(model.detectedLanguage == .french)
        #expect(!model.needDetectLanguage)
    }

    @Test("App links cannot start a query through manual service actions")
    func rejectAppLinks() throws {
        let session = QuerySession(windowType: .none, services: [AppleService()])
        let row = try #require(session.results.rows.first)
        session.edit("  EasyDictD://unknown?text=test  ")
        #expect(!session.model.canQueryText)
        #expect(!session.results.prepareExpansion(row))
        session.results.start(row)
        #expect(!row.result.isLoading)
        session.edit("https://example.com")
        #expect(session.model.canQueryText)
    }

    @Test("Conversion follows the requested target when another window changes languages")
    func conversionTarget() throws {
        let session = QuerySession(windowType: .none, services: [AppleService()])
        let row = try #require(session.results.rows.first)
        for target in [TranslationLanguage.traditionalChinese, .simplifiedChinese] {
            session.model.userTargetLanguage = target == .traditionalChinese ? .simplifiedChinese : .traditionalChinese
            row.result.from = .english
            row.result.to = target
            row.result.translatedResults = ["电话"]
            session.results.receive(row, error: nil, text: "phone", record: false, growth: .batch)
            #expect(row.result.translatedText == (target == .traditionalChinese ? "電話" : "电话"))
        }
    }

    @Test("An earlier window cannot replace the translation of a newer language pair")
    func historyIdentity() throws {
        let saved = Defaults[.queryHistory]
        defer { Defaults[.queryHistory] = saved }
        let manager = QueryRecordManager.shared
        let old = try #require(manager.addRecord(
            queryText: "Hello", fromLanguage: .english, toLanguage: .simplifiedChinese, to: .history
        ))
        let latest = try #require(manager.addRecord(
            queryText: "Hello", fromLanguage: .english, toLanguage: .japanese, to: .history
        ))
        let result = QueryResult()
        result.queryText = "Hello"
        result.from = .english
        result.to = .japanese
        result.translatedResults = ["こんにちは"]
        manager.updateTranslatedResult(result, for: latest, in: .history)
        result.translatedResults = ["stale"]
        manager.updateTranslatedResult(result, for: old, in: .history)
        result.to = .simplifiedChinese
        result.translatedResults = ["你好"]
        manager.updateTranslatedResult(result, for: latest, in: .history)
        let records = Defaults[.queryHistory].filter { $0.queryText == "Hello" }
        #expect(records.count == 1)
        #expect(records.first?.translatedResult == "こんにちは")
    }

    @Test("Append mode combines text cleanly and hides Replace only for appended selections")
    func appendModeCombineAndReplaceEligibility() throws {
        #expect(QuerySession.combinePreviousText("", with: "Hello") == "Hello")
        #expect(QuerySession.combinePreviousText("Hello", with: "") == "Hello")
        #expect(QuerySession.combinePreviousText("  Hello  \n", with: " \n World ") == "Hello\nWorld")
        #expect(QuerySession.combinePreviousText("Hello", with: "   \n  ") == "Hello")
        #expect(QuerySession.combinePreviousText("   \n  ", with: "Hello") == "Hello")

        let monitor = EventMonitor.shared
        let previousEditable = monitor.isSelectedTextEditable
        monitor.isSelectedTextEditable = true
        defer { monitor.isSelectedTextEditable = previousEditable }

        let session = QuerySession(windowType: .none, services: [AppleService()])
        let row = try #require(session.results.rows.first)

        session.model.actionType = .shortcutQuery
        session.model.isAppendedQuery = false
        session.results.reset()
        #expect(row.showReplacement)

        session.model.isAppendedQuery = true
        session.results.reset()
        #expect(!row.showReplacement)

        session.start("standalone", action: .invokeQuery)
        #expect(!session.model.isAppendedQuery)
        #expect(row.showReplacement)
    }

    @Test("Streaming OCR preview skips cached manual language overrides")
    func streamingOCRPreviewSkipsCachedManualLanguageOverride() {
        let model = QueryModel()
        model.userSourceLanguage = .auto
        model.inputText = "Hello"
        model.rememberSourceLanguage(.english)
        model.detectedLanguage = .english

        model.resetDetectedLanguage()
        #expect(model.detectedLanguage == .auto)
        #expect(model.needDetectLanguage)

        model.updateStreamingOCRPreviewText("Hello")
        #expect(model.detectedLanguage == .auto)
        model.updateStreamingOCRPreviewText("Hello world")
        #expect(model.detectedLanguage == .auto)
    }
}

extension AppendModeOCRTests {
    @Test(
        "Deferred append clears stale results and hides Replace on pinned and unpinned windows",
        arguments: [true, false]
    )
    func deferredAppendClearsStaleReplacement(pinned: Bool) throws {
        try withFixedWindowDeferredTest { window, controller in
            controller.session.results.install([AppleService()])
            let row = try #require(controller.session.results.rows.first)
            controller.session.model.actionType = .shortcutQuery
            controller.session.model.isAppendedQuery = false
            controller.session.model.inputText = "A"
            controller.session.results.reset()
            #expect(row.showReplacement)
            row.isExpanded = true
            row.result.translatedResults = ["旧译文"]
            window.isPinned = pinned

            QueryWindowManager.shared.showFloating(.fixed, queryText: "B", autoQuery: false, actionType: .shortcutQuery)

            #expect(controller.session.model.inputText == "A\nB")
            #expect(controller.session.model.isAppendedQuery)
            #expect(window.isPinned == pinned)
            #expect(!row.isExpanded)
            #expect(!row.showReplacement)
            #expect(row.result.translatedText == nil)
        }
    }

    @Test("Merged OCR text is detected when auto-query is disabled while explicit retry language is kept")
    func disabledOCRAutoQueryDetectsMergedText() async throws {
        try await withAppendOCRTestConfig {
            let session = QuerySession(windowType: .none, services: [])
            session.model.userSourceLanguage = .auto
            let chinesePrefix = "这是一段用于测试混合语言检测的中文前文"
            session.edit(chinesePrefix)

            let englishImage = makePlanTestImage("Second line")
            session.recognize(englishImage, action: .ocrQuery, autoQuery: false)
            try await waitForCondition(iterations: 3000) {
                session.model.detectedLanguage == .simplifiedChinese
                    && !session.model.needDetectLanguage
                    && session.model.showAutoLanguage
            }
            #expect(session.model.inputText.hasPrefix("\(chinesePrefix)\n"))
            #expect(session.model.inputText.contains("Second"))

            var isLoading = false
            var finished = false
            session.onLoading = { loading in
                isLoading = loading
                if !loading { finished = true }
            }
            session.model.detectedLanguage = .english
            session.model.needDetectLanguage = false
            session.recognize(englishImage, action: .ocrQuery, autoQuery: false)
            try await waitForCondition(iterations: 3000) { finished && !isLoading }
            #expect(session.model.detectedLanguage == .english)
            #expect(!session.model.needDetectLanguage)
        }
    }

    @Test("Interrupted combined translation resumes after a blank append OCR rollback")
    func rollbackResumesInterruptedCombinedTranslation() async throws {
        try await withAppendOCRTestConfig {
            let translator = SessionTestTranslationService()
            let session = QuerySession(windowType: .none, services: [translator])
            let row = try #require(session.results.rows.first)
            let firstImage = makePlanTestImage("First")
            session.model.userSourceLanguage = .auto
            session.model.userTargetLanguage = .simplifiedChinese
            session.model.actionType = .ocrQuery
            session.model.ocrImage = firstImage
            session.model.inputText = "Hello"
            session.model.detectedLanguage = .english
            session.model.needDetectLanguage = false
            session.model.showAutoLanguage = true
            row.isExpanded = true
            row.result.isCombinedOCRInProgress = true
            row.result.isLoading = true
            row.result.isStreamFinished = false
            row.result.translatedResults = ["partial"]

            session.recognize(makePlanTestImage(""), action: .ocrQuery, autoQuery: true)
            row.result.isCombinedOCRInProgress = false
            row.result.isLoading = false
            row.result.isStreamFinished = true

            try await waitForCondition(iterations: 3000) { translator.recordedRequests.count == 1 }
            #expect(session.model.inputText == "Hello")
            #expect(session.model.ocrImage === firstImage)
            #expect(translator.recordedRequests[0].text == "Hello")
            #expect(translator.recordedRequests[0].from == .english)
            #expect(row.result.translatedText == "[English] Hello")
        }
    }

    @Test("Retained failed row retry is blocked during OCR preview and works after rollback")
    func retainedRowRetryBlockedDuringOCRPreview() async throws {
        try await withAppendOCRTestConfig {
            let translator = SessionTestTranslationService()
            let session = QuerySession(windowType: .none, services: [translator])
            let row = try #require(session.results.rows.first)
            session.model.actionType = .inputQuery
            session.model.inputText = "Hello"
            session.model.detectedLanguage = .english
            session.model.needDetectLanguage = false
            row.isExpanded = true
            row.result.error = QueryError.error(type: .api, message: "failed")

            var isLoading = false
            var finished = false
            session.onLoading = { loading in
                isLoading = loading
                if !loading { finished = true }
            }

            session.recognize(makePlanTestImage(""), action: .ocrQuery, autoQuery: true)
            row.onRetry?()

            try await waitForCondition(iterations: 3000) { finished && !isLoading }
            try? await Task.sleep(for: .milliseconds(100))
            #expect(translator.recordedRequests.isEmpty)
            #expect(session.model.inputText == "Hello")
            #expect(row.result.translatedText == nil)

            row.onRetry?()
            try await waitForCondition(iterations: 3000) { translator.recordedRequests.count == 1 }
            #expect(translator.recordedRequests[0].text == "Hello")
        }
    }

    @Test(
        "Manual row expansion during standalone OCR replays after completion when auto-query is off",
        arguments: [false, true]
    )
    func manualExpansionReplaysAfterStandaloneOCR(appendMode: Bool) async throws {
        try await withAppendOCRTestConfig(appendMode: appendMode) {
            let translator = SessionTestTranslationService()
            let session = QuerySession(windowType: .none, services: [translator])
            let row = try #require(session.results.rows.first)
            session.model.userSourceLanguage = .auto
            if appendMode { session.edit("Hello") }

            session.recognize(makePlanTestImage("Second line"), action: .ocrQuery, autoQuery: false)
            if appendMode {
                row.toggle()
            } else {
                row.isExpanded = true
                row.onToggle?()
            }
            #expect(translator.recordedRequests.isEmpty)

            try await waitForCondition(iterations: 3000) { translator.recordedRequests.count == 1 }
            #expect(row.isExpanded)
            #expect(row.wasManuallyExpanded)
            #expect(translator.recordedRequests[0].text == session.model.queryText)
            #expect(translator.recordedRequests[0].text.contains("Second"))
            if appendMode {
                #expect(translator.recordedRequests[0].text.hasPrefix("Hello\n"))
            }
        }
    }

    @Test("Whitespace-only OCR success rollback keeps Replace disabled across retry")
    func whitespaceOnlyOCRSuccessRollbackKeepsReplaceDisabled() async throws {
        try await withAppendOCRTestConfig(editable: true) {
            let translator = SessionTestTranslationService()
            let whitespaceOCR = StubStaticOCRService(text: "   \n  ", language: .english)
            let session = QuerySession(windowType: .none, services: [translator], ocrService: whitespaceOCR)
            let row = try #require(session.results.rows.first)

            session.start("Hello", action: .autoSelectQuery)
            try await waitForCondition(iterations: 3000) { translator.recordedRequests.count == 1 }
            #expect(row.showReplacement)

            var isLoading = false
            var finished = false
            session.onLoading = { loading in
                isLoading = loading
                if !loading { finished = true }
            }

            session.recognize(makePlanTestImage("ignored"), action: .ocrQuery, autoQuery: true)
            #expect(!row.showReplacement)

            try await waitForCondition(iterations: 3000) { finished && !isLoading }
            #expect(session.model.inputText == "Hello")
            #expect(session.model.actionType == .autoSelectQuery)
            #expect(!session.model.isAppendedQuery)
            #expect(session.model.isReplacementInvalidated)
            #expect(!row.showReplacement)

            session.retry(language: .auto)
            try await waitForCondition(iterations: 3000) { translator.recordedRequests.count == 2 }
            #expect(session.model.isReplacementInvalidated)
            #expect(!row.showReplacement)
        }
    }

    @Test("Switching from OCR to non-OCR query reapplies remembered source language without redetecting")
    func nonOCRStartReappliesSavedSourceLanguageAfterOCR() async throws {
        try await withAppendOCRTestConfig {
            let translator = SessionTestTranslationService()
            let session = QuerySession(windowType: .none, services: [translator])
            session.model.userSourceLanguage = .auto
            session.model.userTargetLanguage = .simplifiedChinese
            session.model.inputText = "bonjour"
            session.model.rememberSourceLanguage(.japanese)

            session.model.actionType = .ocrQuery
            session.model.ocrImage = makePlanTestImage("OCR")
            session.model.inputText = "other text"
            session.model.detectedLanguage = .english
            session.model.needDetectLanguage = false

            session.start("bonjour", action: .invokeQuery)
            #expect(session.model.ocrImage == nil)
            #expect(!session.model.needDetectLanguage)
            #expect(session.model.detectedLanguage == .japanese)
            try await waitForCondition(iterations: 3000) { translator.recordedRequests.count == 1 }
            #expect(translator.recordedRequests[0].text == "bonjour")
            #expect(translator.recordedRequests[0].from == .japanese)

            session.model.actionType = .ocrQuery
            session.model.ocrImage = makePlanTestImage("OCR")
            session.model.detectedLanguage = .english
            session.model.needDetectLanguage = false

            session.start("bonjour", action: .invokeQuery)
            #expect(session.model.ocrImage == nil)
            #expect(!session.model.needDetectLanguage)
            #expect(session.model.detectedLanguage == .japanese)
            try await waitForCondition(iterations: 3000) { translator.recordedRequests.count == 2 }
            #expect(translator.recordedRequests[1].text == "bonjour")
            #expect(translator.recordedRequests[1].from == .japanese)
        }
    }

    @Test("Model change during appended OCR defers querying until commit and survives failure")
    func modelChangeDuringAppendedOCRDefersQueryAndSurvivesFailure() async throws {
        try await withAppendOCRTestConfig {
            let originalTranslator = SessionTestTranslationService()
            let replacementTranslator = SessionTestTranslationService()
            let controllableOCR = StubControllableOCRService()
            let session = QuerySession(windowType: .none, services: [originalTranslator], ocrService: controllableOCR)
            session.results.serviceProvider = { _, _ in replacementTranslator }
            let originalRow = try #require(session.results.rows.first)
            let serviceID = originalTranslator.serviceTypeWithUniqueIdentifier()

            session.start("Hello", action: .inputQuery)
            try await waitForCondition(iterations: 3000) { originalTranslator.recordedRequests.count == 1 }
            #expect(originalRow.result.translatedText == "[English] Hello")

            var isLoading = false
            var finished = false
            session.onLoading = { loading in
                isLoading = loading
                if !loading { finished = true }
            }

            session.recognize(makePlanTestImage("B1"), action: .ocrQuery, autoQuery: true)
            try await waitForCondition(iterations: 3000) { controllableOCR.isPending }
            controllableOCR.emit("partial")
            try await waitForCondition(iterations: 3000) { session.model.inputText == "Hello\npartial" }

            session.updateService(serviceID, autoQuery: true)
            #expect(replacementTranslator.recordedRequests.isEmpty)
            #expect(session.results.rows.first === originalRow)

            finished = false
            controllableOCR.fail()
            try await waitForCondition(iterations: 3000) { finished && !isLoading }
            try? await Task.sleep(for: .milliseconds(50))
            #expect(session.model.inputText == "Hello")
            #expect(replacementTranslator.recordedRequests.isEmpty)
            #expect(session.results.rows.first === originalRow)
            #expect(originalRow.result.translatedText == "[English] Hello")

            session.recognize(makePlanTestImage("B2"), action: .ocrQuery, autoQuery: true)
            try await waitForCondition(iterations: 3000) { controllableOCR.isPending }
            controllableOCR.emit("world")
            try await waitForCondition(iterations: 3000) { session.model.inputText == "Hello\nworld" }
            session.updateService(serviceID, autoQuery: true)
            #expect(replacementTranslator.recordedRequests.isEmpty)

            controllableOCR.finish("world")
            try await waitForCondition(iterations: 3000) { replacementTranslator.recordedRequests.count == 1 }
            #expect(replacementTranslator.recordedRequests[0].text == "Hello\nworld")
            #expect(session.results.rows.first?.service === replacementTranslator)
        }
    }

    @Test("Collapsing an interrupted combined row during append keeps it disabled after rollback")
    func rollbackDoesNotResumeCollapsedCombinedRow() async throws {
        try await withAppendOCRTestConfig {
            let translator = SessionTestTranslationService()
            let controllableOCR = StubControllableOCRService()
            let session = QuerySession(windowType: .none, services: [translator], ocrService: controllableOCR)
            let row = try #require(session.results.rows.first)
            let firstImage = makePlanTestImage("First")
            session.model.userSourceLanguage = .auto
            session.model.userTargetLanguage = .simplifiedChinese
            session.model.actionType = .ocrQuery
            session.model.ocrImage = firstImage
            session.model.inputText = "Hello"
            session.model.detectedLanguage = .english
            session.model.needDetectLanguage = false
            session.model.showAutoLanguage = true
            row.isExpanded = true
            row.service.enabledQuery = true
            row.result.isCombinedOCRInProgress = true
            row.result.isLoading = true
            row.result.isStreamFinished = false
            row.result.translatedResults = ["partial"]

            var isLoading = false
            var finished = false
            session.onLoading = { loading in
                isLoading = loading
                if !loading { finished = true }
            }

            session.recognize(makePlanTestImage("Second"), action: .ocrQuery, autoQuery: true)
            try await waitForCondition(iterations: 3000) { controllableOCR.isPending }
            row.result.isCombinedOCRInProgress = false
            row.result.isLoading = false
            row.result.isStreamFinished = true

            row.toggle()
            #expect(!row.isExpanded)
            #expect(!row.service.enabledQuery)

            controllableOCR.fail()
            try await waitForCondition(iterations: 3000) { finished && !isLoading }
            try? await Task.sleep(for: .milliseconds(100))
            #expect(session.model.inputText == "Hello")
            #expect(session.model.ocrImage === firstImage)
            #expect(!row.isExpanded)
            #expect(!row.service.enabledQuery)
            #expect(translator.recordedRequests.isEmpty)
        }
    }

    @Test("Deferred manual expansion during appended OCR replays after rollback")
    func deferredExpansionReplaysAfterOCRRollback() async throws {
        try await withAppendOCRTestConfig {
            let translator = SessionTestTranslationService(autoQuery: false)
            let controllableOCR = StubControllableOCRService()
            let session = QuerySession(windowType: .none, services: [translator], ocrService: controllableOCR)
            let row = try #require(session.results.rows.first)
            session.model.userSourceLanguage = .auto
            session.model.inputText = "Hello"
            session.model.detectedLanguage = .english
            session.model.needDetectLanguage = false

            session.recognize(makePlanTestImage("B"), action: .ocrQuery, autoQuery: false)
            try await waitForCondition(iterations: 3000) { controllableOCR.isPending }
            row.toggle()
            #expect(row.isExpanded)
            #expect(translator.recordedRequests.isEmpty)

            controllableOCR.finish("   ")
            try await waitForCondition(iterations: 3000) { translator.recordedRequests.count == 1 }
            #expect(session.model.inputText == "Hello")
            #expect(row.isExpanded)
            #expect(translator.recordedRequests[0].text == "Hello")
        }
    }

    @Test("Collapsing a row after changing its model cancels the deferred query on OCR commit")
    func collapsingRowCancelsDeferredModelQuery() async throws {
        try await withAppendOCRTestConfig {
            let original = SessionTestTranslationService()
            let replacement = SessionTestTranslationService()
            let controllableOCR = StubControllableOCRService()
            let session = QuerySession(windowType: .none, services: [original], ocrService: controllableOCR)
            session.results.serviceProvider = { _, _ in replacement }
            let row = try #require(session.results.rows.first)

            session.start("Hello", action: .inputQuery)
            try await waitForCondition(iterations: 3000) { original.recordedRequests.count == 1 }
            #expect(row.isExpanded)

            var isLoading = false
            var finished = false
            session.onLoading = { loading in
                isLoading = loading
                if !loading { finished = true }
            }

            session.recognize(makePlanTestImage("B"), action: .ocrQuery, autoQuery: false)
            try await waitForCondition(iterations: 3000) { controllableOCR.isPending }
            session.updateService(original.serviceTypeWithUniqueIdentifier(), autoQuery: true)
            row.toggle()
            #expect(!row.isExpanded)

            controllableOCR.finish("world")
            try await waitForCondition(iterations: 3000) { finished && !isLoading }
            try? await Task.sleep(for: .milliseconds(100))
            #expect(session.model.inputText == "Hello\nworld")
            #expect(!row.isExpanded)
            #expect(replacement.recordedRequests.isEmpty)
        }
    }

    @Test("Manual-only services execute deferred model changes and expansions when OCR auto-query is on")
    func manualOnlyServicesExecuteDeferredActionsWhenAutoQueryOn() async throws {
        try await withAppendOCRTestConfig {
            let manualModelService = SessionTestTranslationService(type: .apple, autoQuery: false)
            let replacedManualService = SessionTestTranslationService(type: .apple, autoQuery: false)
            let manualExpandService = SessionTestTranslationService(type: .youdao, autoQuery: false)
            let controllableOCR = StubControllableOCRService()
            let session = QuerySession(
                windowType: .none,
                services: [manualModelService, manualExpandService],
                ocrService: controllableOCR
            )
            session.results.serviceProvider = { _, _ in replacedManualService }
            let expandRow = try #require(session.results.rows.last)

            session.edit("Hello")
            session.recognize(makePlanTestImage("B"), action: .ocrQuery, autoQuery: true)
            try await waitForCondition(iterations: 3000) { controllableOCR.isPending }
            session.updateService(manualModelService.serviceTypeWithUniqueIdentifier(), autoQuery: true)
            expandRow.toggle()
            #expect(replacedManualService.recordedRequests.isEmpty)
            #expect(manualExpandService.recordedRequests.isEmpty)

            controllableOCR.finish("world")
            try await waitForCondition(iterations: 3000) {
                replacedManualService.recordedRequests.count == 1 && manualExpandService.recordedRequests.count == 1
            }
            #expect(replacedManualService.recordedRequests[0].text == "Hello\nworld")
            #expect(manualExpandService.recordedRequests[0].text == "Hello\nworld")
            #expect(expandRow.isExpanded)
        }
    }

    @Test("OCR rollback resumes pending language detection for edited input")
    func ocrRollbackResumesPendingLanguageDetection() async throws {
        try await withAppendOCRTestConfig {
            let controllableOCR = StubControllableOCRService()
            let session = QuerySession(windowType: .none, services: [], ocrService: controllableOCR)
            session.model.userSourceLanguage = .auto
            session.model.inputText = "Hello"
            session.model.detectedLanguage = .english
            session.model.needDetectLanguage = false

            session.edit("你好，这是一段用于验证回滚语言检测的中文句子")
            #expect(session.model.needDetectLanguage)
            #expect(session.model.detectedLanguage == .english)

            session.recognize(makePlanTestImage("B"), action: .ocrQuery, autoQuery: true)
            try await waitForCondition(iterations: 3000) { controllableOCR.isPending }
            controllableOCR.fail()

            try await waitForCondition(iterations: 3000) {
                !session.model.needDetectLanguage && session.model.detectedLanguage == .simplifiedChinese
            }
            #expect(session.model.inputText == "你好，这是一段用于验证回滚语言检测的中文句子")
        }
    }

    @Test("Standalone deferred selection after turning off Append Mode restores Replace eligibility")
    func standaloneDeferredSelectionRestoresReplaceAfterAppendModeOff() throws {
        try withFixedWindowDeferredTest { window, controller in
            controller.session.results.install([SessionTestTranslationService()])
            let row = try #require(controller.session.results.rows.first)
            controller.session.model.actionType = .autoSelectQuery
            controller.session.model.inputText = "A\nB"
            controller.session.model.isAppendedQuery = true
            controller.session.results.reset()
            #expect(!row.showReplacement)

            window.isPinned = false
            AppConfiguration.shared.enableAppendMode = false
            QueryWindowManager.shared.showFloating(
                .fixed,
                queryText: "C",
                autoQuery: false,
                actionType: .autoSelectQuery
            )
            #expect(!controller.session.model.isAppendedQuery)
            #expect(row.showReplacement)
        }
    }

    @Test("Editing appended OCR aggregate preserves edits across retry and language change")
    func editingAppendedOCRTextPreservesEditsOnRetry() async throws {
        try await withAppendOCRTestConfig {
            let translator = SessionTestTranslationService()
            let staticOCR = StubStaticOCRService(text: "Second", language: .english)
            let session = QuerySession(windowType: .none, services: [translator], ocrService: staticOCR)
            session.model.userSourceLanguage = .auto
            session.start("First", action: .inputQuery)
            try await waitForCondition(iterations: 3000) { translator.recordedRequests.count == 1 }

            session.recognize(makePlanTestImage("Second"), action: .ocrQuery, autoQuery: true)
            try await waitForCondition(iterations: 3000) { translator.recordedRequests.count == 2 }
            #expect(session.model.inputText == "First\nSecond")
            #expect(staticOCR.callCount == 1)

            session.edit("First edited\nSecond edited")
            #expect(session.model.ocrImage == nil)
            #expect(session.model.actionType == .inputQuery)

            session.retry(language: .english)
            try await waitForCondition(iterations: 3000) { translator.recordedRequests.count == 3 }
            #expect(staticOCR.callCount == 1)
            #expect(session.model.inputText == "First edited\nSecond edited")
            #expect(translator.recordedRequests[2].text == "First edited\nSecond edited")
        }
    }
}

@MainActor
private func withFixedWindowDeferredTest(
    _ body: (QueryWindow, QueryViewController) throws -> ()
) throws {
    let config = AppConfiguration.shared
    let prevAppend = config.enableAppendMode
    let prevAutoSelect = config.autoQuerySelectedText
    let prevPinOnDisplay = config.pinWindowWhenDisplayed
    let prevAutoCopy = config.autoCopySelectedText
    let prevEditable = EventMonitor.shared.isSelectedTextEditable
    config.enableAppendMode = true
    config.autoQuerySelectedText = false
    config.pinWindowWhenDisplayed = false
    config.autoCopySelectedText = false
    EventMonitor.shared.isSelectedTextEditable = true

    let window = try #require(QueryWindowManager.shared.window(with: .fixed))
    let controller = window.controller
    let originalServices = controller.session.results.services
    defer {
        window.isPinned = false
        window.orderOut(nil)
        controller.cancelAutoQuery()
        controller.session.results.install(originalServices)
        controller.reset()
        config.enableAppendMode = prevAppend
        config.autoQuerySelectedText = prevAutoSelect
        config.pinWindowWhenDisplayed = prevPinOnDisplay
        config.autoCopySelectedText = prevAutoCopy
        EventMonitor.shared.isSelectedTextEditable = prevEditable
    }
    try body(window, controller)
}

@MainActor
private func withAppendOCRTestConfig(
    appendMode: Bool = true,
    editable: Bool? = nil,
    _ body: () async throws -> ()
) async throws {
    let config = AppConfiguration.shared
    let prevAppend = config.enableAppendMode
    let prevOCRService = Defaults[.ocrServiceID]
    let prevRecords = config.enableQueryRecords
    let prevEditable = EventMonitor.shared.isSelectedTextEditable
    config.enableAppendMode = appendMode
    config.enableQueryRecords = false
    Defaults[.ocrServiceID] = ServiceType.apple.rawValue
    if let editable { EventMonitor.shared.isSelectedTextEditable = editable }
    defer {
        config.enableAppendMode = prevAppend
        config.enableQueryRecords = prevRecords
        Defaults[.ocrServiceID] = prevOCRService
        EventMonitor.shared.isSelectedTextEditable = prevEditable
    }
    try await body()
}

private func makePlanTestImage(_ text: String) -> NSImage {
    let size = NSSize(width: 480, height: 120)
    let image = NSImage(size: size)
    image.lockFocus()
    NSColor.white.setFill()
    NSRect(origin: .zero, size: size).fill()
    if !text.isEmpty {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 42, weight: .regular),
            .foregroundColor: NSColor.black,
        ]
        (text as NSString).draw(at: NSPoint(x: 24, y: 36), withAttributes: attributes)
    }
    image.unlockFocus()
    return image
}

private func waitForCondition(iterations: Int = 600, _ condition: () -> Bool) async throws {
    for _ in 0 ..< iterations {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    try #require(condition())
}

// MARK: - StubStaticOCRService

private final class StubStaticOCRService: QueryService {
    // MARK: Lifecycle

    convenience init(text: String, language: TranslationLanguage) {
        self.init(); self.text = text; self.language = language
    }

    // MARK: Internal

    var callCount: Int { lock.withLock { calls } }

    override func serviceType() -> ServiceType { .apple }

    override func ocr(_: NSImage, from _: TranslationLanguage, to _: TranslationLanguage) async throws -> OCRResult? {
        lock.withLock { calls += 1 }
        let result = OCRResult(); result.mergedText = text; result.from = language; return result
    }

    // MARK: Private

    private let lock = NSLock()
    private var calls = 0
    private var text: String = ""
    private var language: TranslationLanguage = .english
}

// MARK: - StubControllableOCRService

private final class StubControllableOCRService: QueryService {
    // MARK: Internal

    var isPending: Bool { lock.withLock { continuation != nil } }

    override func serviceType() -> ServiceType { .apple }

    override func ocr(
        _: NSImage, from _: TranslationLanguage, to _: TranslationLanguage,
        onDelta: @escaping @Sendable (String) -> ()
    ) async throws
        -> OCRResult? {
        try await withCheckedThrowingContinuation { continuation in
            lock.withLock { self.callback = onDelta; self.continuation = continuation }
        }
    }

    func emit(_ delta: String) { lock.withLock { callback }?(delta) }
    func fail() { takeContinuation()?.resume(throwing: CocoaError(.fileReadUnknown)) }
    func finish(_ text: String, language: TranslationLanguage = .english) {
        let result = OCRResult(); result.mergedText = text; result.from = language
        takeContinuation()?.resume(returning: result)
    }

    // MARK: Private

    private let lock = NSLock()
    private var callback: (@Sendable (String) -> ())?
    private var continuation: CheckedContinuation<OCRResult?, Error>?

    private func takeContinuation() -> CheckedContinuation<OCRResult?, Error>? {
        lock.withLock { defer { continuation = nil; callback = nil }; return continuation }
    }
}

// MARK: - SessionTestTranslationService

private final class SessionTestTranslationService: QueryService {
    // MARK: Lifecycle

    convenience init(type: ServiceType = .apple, autoQuery: Bool = true) {
        self.init()
        self.customType = type
        self.autoQueryEnabled = autoQuery
    }

    // MARK: Internal

    override var enabledAutoQuery: Bool {
        get { autoQueryEnabled }
        set { autoQueryEnabled = newValue }
    }

    var recordedRequests: [(text: String, from: TranslationLanguage)] {
        lock.withLock { requests }
    }

    override func serviceType() -> ServiceType { customType }
    override func name() -> String { "SessionTest" }
    override func apiKeyRequirement() -> ServiceAPIKeyRequirement { .none }

    override func translate(
        _ text: String,
        from: TranslationLanguage,
        to: TranslationLanguage
    ) async throws
        -> QueryResult {
        lock.withLock { requests.append((text, from)) }
        let result = result ?? QueryResult()
        result.queryText = text
        result.from = from
        result.to = to
        result.translatedResults = ["[\(from.rawValue)] \(text)"]
        return result
    }

    // MARK: Private

    private let lock = NSLock()
    private var requests: [(text: String, from: TranslationLanguage)] = []
    private var customType: ServiceType = .apple
    private var autoQueryEnabled = true
}
