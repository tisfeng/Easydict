//
//  ResultRowTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Defaults
@testable import Easydict
import Testing

// MARK: - ResultRowTests

@MainActor
@Suite("Query result lifetime", .tags(.unit))
struct ResultRowTests {
    // MARK: Internal

    @Test("Queued stream callbacks consume completion once per request and reset")
    func streamCompletion() {
        let row = ResultRowState(service: OpenAIService(), onlyService: true)
        row.beginRequest()
        row.result.isStreamFinished = false
        #expect(!row.consumeCompletion())
        row.result.isStreamFinished = true
        #expect(row.consumeCompletion())
        #expect(!row.consumeCompletion())
        row.beginRequest()
        row.result.isStreamFinished = true
        #expect(row.consumeCompletion())
        row.service.resetServiceResult()
        row.synchronize()
        row.result.isStreamFinished = true
        #expect(row.consumeCompletion())
    }

    @Test("Expand state waits for visible content and empty stream chunks keep loading")
    func expandStateAndEmptyStreamLoading() {
        let service = OpenAIService()
        service.hideThinkTagContent = true
        let session = QuerySession(windowType: .fixed, services: [service])
        let row = session.results.rows[0]
        row.beginRequest()
        row.result.isLoading = true
        row.result.isStreamFinished = false
        #expect(row.isExpanded && !row.showsContent)

        session.results.receive(row, error: nil, text: "hello", record: false, growth: .incremental)
        #expect(row.result.isLoading && !row.showsContent)

        for prefix in [" \n", "<think>one", "<think>one</think>"] {
            service.updateResultText(prefix, queryType: .translation, result: row.result)
            session.results.receive(row, error: nil, text: "hello", record: false, growth: .incremental)
            #expect(row.result.isLoading && !row.showsContent)
        }

        service.updateResultText("<think>one</think>你好", queryType: .translation, result: row.result)
        session.results.receive(row, error: nil, text: "hello", record: false, growth: .incremental)
        #expect(!row.result.isLoading && row.showsContent)

        row.toggle()
        #expect(!row.showsContent)
    }

    @Test("Folding the row during an incremental translation preserves selection and the next chunk")
    func collapseDuringTranslation() throws {
        let service = AppleService()
        let row = ResultRowState(service: service, onlyService: true)
        let cell = ResultCardView(frame: NSRect(x: 0, y: 0, width: 504, height: 300))
        row.result.translatedResults = ["A long translation.\n译文内容应保持原样。"]
        row.isExpanded = true
        cell.display(row)
        let body = try #require(cell.subviews.compactMap { $0 as? ResultContentView }.first)
        let text = try #require(body.subviews.compactMap { $0 as? NSTextView }.first { !$0.isHidden })
        let selection = NSRange(location: 2, length: 4)
        text.setSelectedRange(selection)
        row.toggle()
        cell.display(row)
        row.toggle()
        cell.display(row)
        #expect(text.selectedRange() == selection && text.superview === body)
        row.result.translatedResults = ["Updated output."]
        cell.display(row)
        #expect(text.string == "Updated output.")
    }

    @Test("Reopening a pending row keeps the same request but cancels a superseded one before the first chunk")
    func expandWhileLoading() throws {
        let session = QuerySession(windowType: .fixed, services: [AppleService()])
        let row = try #require(session.results.rows.first)
        let model = session.model
        let identifier = row.service.serviceTypeWithUniqueIdentifier()
        model.inputText = "Original"
        row.result.queryText = model.queryText
        row.result.isLoading = true
        var stopped = false
        model.setStop({ stopped = true }, serviceType: identifier)
        #expect(!session.results.prepareExpansion(row))
        #expect(!stopped && row.result.isLoading)
        model.inputText = "Replacement"
        #expect(session.results.prepareExpansion(row))
        #expect(stopped && row.isExpanded && !row.result.isLoading)
    }

    @Test("An old WebKit navigation cannot deliver dictionary text to a replacement query", .timeLimit(.minutes(1)))
    func replacingDictionaryEntry() async throws {
        let service = MDictService()
        let row = ResultRowState(service: service, onlyService: true)
        defer { row.discardDocument() }
        try render("Obsolete definition", in: row)
        service.resetServiceResult()
        try render("Replacement definition", in: row)
        await waitForText(in: row)
        #expect(row.result.copiedText?.trim() == "Replacement definition")
        #expect(row.documentHeight > 0 && !row.awaitingDictionary)
    }

    @Test("A dictionary measured while folded is ready for reverse translation on reopening", .timeLimit(.minutes(1)))
    func foldWhileMeasuringDictionary() async throws {
        let row = ResultRowState(service: MDictService(), onlyService: true)
        defer { row.discardDocument() }
        let model = row.result.queryModel
        model.inputText = "good"
        row.result.queryText = model.queryText
        row.result.isLoading = true
        try render("pleasant, enjoyable", in: row)
        row.toggle()
        await waitForText(in: row)
        #expect(!row.isExpanded && !row.result.isLoading)
        row.toggle()
        model.userSourceLanguage = .auto
        model.userTargetLanguage = .auto
        let reverse = try #require(ReverseTranslation(model: model, result: row.result, streaming: false))
        #expect(reverse.input?.trim() == "pleasant, enjoyable")
    }

    // MARK: Private

    private func render(_ text: String, in row: ResultRowState) throws {
        let path = try #require(Bundle.main.url(forResource: "MDictEntryScript", withExtension: "js"))
        let script = try String(contentsOf: path, encoding: .utf8)
        row.synchronize()
        row.isExpanded = true
        row.result.htmlString = "<html><head><script>\(script)</script></head><body>\(text)</body></html>"
        _ = row.dictionaryView(width: 384)
    }

    private func waitForText(in row: ResultRowState) async {
        let (changes, updates) = AsyncStream<()>.makeStream(bufferingPolicy: .bufferingNewest(1))
        row.onChange = { updates.yield(()) }
        defer { updates.finish() }
        for await _ in changes {
            if row.result.copiedText != nil || row.dictionaryFailed { break }
        }
    }
}

extension AppendModeOCRTests {
    @Test("Clearing input cancels deferred model-change query while refreshing service config on next start")
    func clearingInputCancelsDeferredModelQueryAndRefreshesConfig() async throws {
        try await withAppendOCRTestConfig {
            let testUUID = "test-clear-cancel-\(UUID().uuidString)"
            let configService = CustomOpenAIService()
            configService.uuid = testUUID
            let usageKey = configService.serviceUsageStatusKey
            Defaults[usageKey] = .alwaysOff
            defer { Defaults.reset(usageKey) }

            let original = SessionTestTranslationService(type: .customOpenAI, uuid: testUUID, autoQuery: false)
            let session = QuerySession(windowType: .none, services: [original])
            let originalRow = try #require(session.results.rows.first)
            originalRow.service.enabledQuery = true
            let serviceID = original.serviceTypeWithUniqueIdentifier()

            session.edit("Hello")
            session.recognize(makePlanTestImage("Second line"), action: .ocrQuery, autoQuery: true)
            session.updateService(serviceID, autoQuery: true)
            #expect(session.results.rows.first === originalRow)

            session.clear()
            session.start("Fresh text", action: .inputQuery)
            try? await Task.sleep(for: .milliseconds(100))

            let currentRow = try #require(session.results.rows.first)
            #expect(currentRow !== originalRow)
            #expect(currentRow.service is CustomOpenAIService)
            #expect(currentRow.service.serviceUsageStatus() == .alwaysOff)
            #expect(!currentRow.isExpanded)
            #expect(currentRow.result.queryText.isEmpty)
            #expect(!currentRow.result.isLoading)
        }
    }

    @Test("URL OCR replays manual expansion while keeping auto-query skipped and app URLs blocked")
    func urlOCRReplaysManualExpansionWhileSkippingAutoAndBlockingAppURL() async throws {
        try await withAppendOCRTestConfig(appendMode: false) {
            let autoTranslator = SessionTestTranslationService(type: .youdao, autoQuery: true)
            let manualTranslator = SessionTestTranslationService(type: .apple, autoQuery: false)
            let session = QuerySession(windowType: .none, services: [autoTranslator, manualTranslator])
            let manualRow = try #require(session.results.rows.last)

            session.recognize(makePlanTestImage("https://example.com", width: 720), action: .ocrQuery, autoQuery: true)
            manualRow.isExpanded = true
            manualRow.onToggle?()

            try await waitForCondition(iterations: 3000) { manualTranslator.recordedRequests.count == 1 }
            try? await Task.sleep(for: .milliseconds(100))
            #expect(session.model.inputText.trim() == "https://example.com")
            #expect(manualTranslator.recordedRequests[0].text == "https://example.com")
            #expect(autoTranslator.recordedRequests.isEmpty)

            let blockedAuto = SessionTestTranslationService(type: .youdao, autoQuery: true)
            let blockedManual = SessionTestTranslationService(type: .apple, autoQuery: false)
            let blockedSession = QuerySession(windowType: .none, services: [blockedAuto, blockedManual])
            let blockedManualRow = try #require(blockedSession.results.rows.last)
            var isLoading = false
            var finished = false
            blockedSession.onLoading = { loading in
                isLoading = loading
                if !loading { finished = true }
            }

            blockedSession.recognize(
                makePlanTestImage("easydict://query?text=hello", width: 880),
                action: .ocrQuery,
                autoQuery: true
            )
            blockedManualRow.isExpanded = true
            blockedManualRow.onToggle?()

            try await waitForCondition(iterations: 3000) { finished && !isLoading }
            try? await Task.sleep(for: .milliseconds(100))
            #expect(blockedSession.model.inputText.lowercased().contains("easydict://"))
            #expect(blockedAuto.recordedRequests.isEmpty)
            #expect(blockedManual.recordedRequests.isEmpty)
        }
    }

    @Test("Collapsing a row after model change keeps it disabled on OCR rollback and reloads on reopen")
    func collapsingRowAfterModelChangeSkipsRollbackQueryAndReloadsOnReopen() async throws {
        try await withAppendOCRTestConfig {
            let testUUID = "test-rollback-collapse-\(UUID().uuidString)"
            let original = SessionTestTranslationService(type: .customOpenAI, uuid: testUUID)
            let session = QuerySession(windowType: .none, services: [original])
            let originalRow = try #require(session.results.rows.first)
            let serviceID = original.serviceTypeWithUniqueIdentifier()

            session.start("Hello", action: .inputQuery)
            try await waitForCondition(iterations: 3000) { original.recordedRequests.count == 1 }
            #expect(originalRow.isExpanded)

            var isLoading = false
            var finished = false
            session.onLoading = { loading in
                isLoading = loading
                if !loading { finished = true }
            }

            session.recognize(makePlanTestImage(""), action: .ocrQuery, autoQuery: true)
            session.updateService(serviceID, autoQuery: true)
            originalRow.toggle()
            #expect(!originalRow.isExpanded)
            #expect(!originalRow.service.enabledQuery)

            try await waitForCondition(iterations: 3000) { finished && !isLoading }
            try? await Task.sleep(for: .milliseconds(100))
            #expect(session.model.inputText == "Hello")
            #expect(session.results.rows.first === originalRow)
            #expect(!originalRow.isExpanded)
            #expect(!originalRow.service.enabledQuery)
            #expect(original.recordedRequests.count == 1)

            originalRow.toggle()
            try await waitForCondition(iterations: 3000) {
                guard let current = session.results.rows.first, current !== originalRow else { return false }
                return current.result.queryText == "Hello"
            }
            let reopenedRow = try #require(session.results.rows.first)
            #expect(reopenedRow.service is CustomOpenAIService)
            #expect(reopenedRow.isExpanded)
            #expect(reopenedRow.result.queryText == "Hello")
            #expect(original.recordedRequests.count == 1)
        }
    }

    @Test("Retrying in-flight OCR preserves queued model change for manual-only service")
    func retryingInFlightOCRPreservesDeferredModelChange() async throws {
        try await withAppendOCRTestConfig {
            let testUUID = "test-retry-preserve-\(UUID().uuidString)"
            let configService = CustomOpenAIService()
            configService.uuid = testUUID
            let usageKey = configService.serviceUsageStatusKey
            Defaults[usageKey] = .alwaysOff
            defer { Defaults.reset(usageKey) }

            let original = SessionTestTranslationService(type: .customOpenAI, uuid: testUUID, autoQuery: false)
            let session = QuerySession(windowType: .none, services: [original])
            let originalRow = try #require(session.results.rows.first)
            originalRow.service.enabledQuery = true
            let serviceID = original.serviceTypeWithUniqueIdentifier()

            session.edit("Hello")
            session.recognize(makePlanTestImage("Second line"), action: .ocrQuery, autoQuery: true)
            session.updateService(serviceID, autoQuery: true)
            session.retry(language: .english)

            try await waitForCondition(iterations: 3000) {
                guard let current = session.results.rows.first, current !== originalRow else { return false }
                return current.result.queryText.contains("Second")
            }
            let replacedRow = try #require(session.results.rows.first)
            #expect(replacedRow.service is CustomOpenAIService)
            #expect(replacedRow.service.serviceUsageStatus() == .alwaysOff)
            #expect(replacedRow.isExpanded)
            #expect(replacedRow.result.queryText.hasPrefix("Hello\n"))
            #expect(replacedRow.result.queryText.contains("Second"))
        }
    }

    @Test("Reordering services during standalone OCR preserves deferred manual expansion")
    func reorderingServicesDuringStandaloneOCRPreservesDeferredExpansion() async throws {
        try await withAppendOCRTestConfig(appendMode: false) {
            let first = SessionTestTranslationService(type: .youdao, autoQuery: false)
            let second = SessionTestTranslationService(type: .apple, autoQuery: false)
            let session = QuerySession(windowType: .none, services: [first, second])
            let secondRow = try #require(session.results.rows.last)

            session.recognize(makePlanTestImage("Hello world"), action: .ocrQuery, autoQuery: false)
            secondRow.isExpanded = true
            secondRow.onToggle?()

            let reorderedSecond = SessionTestTranslationService(type: .apple, autoQuery: false)
            let reorderedFirst = SessionTestTranslationService(type: .youdao, autoQuery: false)
            session.results.install([reorderedSecond, reorderedFirst])

            try await waitForCondition(iterations: 3000) { reorderedSecond.recordedRequests.count == 1 }
            try? await Task.sleep(for: .milliseconds(100))
            let activeRow = try #require(session.results.rows.first)
            #expect(activeRow.isExpanded)
            #expect(reorderedSecond.recordedRequests[0].text.contains("Hello"))
            #expect(reorderedFirst.recordedRequests.isEmpty)
        }
    }

    @Test("Consuming a deferred model update before start does not force the next manual-only query")
    func consumingDeferredModelUpdateBeforeStartDoesNotForceNextManualQuery() async throws {
        try await withAppendOCRTestConfig {
            let testUUID = "test-consume-before-start-\(UUID().uuidString)"
            let configService = CustomOpenAIService()
            configService.uuid = testUUID
            let usageKey = configService.serviceUsageStatusKey
            Defaults[usageKey] = .alwaysOff
            defer { Defaults.reset(usageKey) }

            let original = SessionTestTranslationService(type: .customOpenAI, uuid: testUUID, autoQuery: false)
            let session = QuerySession(windowType: .none, services: [original])
            let originalRow = try #require(session.results.rows.first)
            originalRow.service.enabledQuery = true
            let serviceID = original.serviceTypeWithUniqueIdentifier()

            session.edit("Hello")
            session.recognize(makePlanTestImage("Second line"), action: .ocrQuery, autoQuery: true)
            session.updateService(serviceID, autoQuery: true)
            session.edit("Edited text")

            originalRow.isExpanded = true
            originalRow.onToggle?()
            try await waitForCondition(iterations: 3000) {
                guard let current = session.results.rows.first, current !== originalRow else { return false }
                return current.result.queryText == "Edited text"
            }

            session.start("Next text", action: .inputQuery)
            try? await Task.sleep(for: .milliseconds(100))
            let currentRow = try #require(session.results.rows.first)
            #expect(currentRow.service is CustomOpenAIService)
            #expect(!currentRow.isExpanded)
            #expect(currentRow.result.queryText.isEmpty)
            #expect(!currentRow.result.isLoading)
        }
    }

    @Test("Clearing input then starting non-append OCR refreshes stale enabled service config")
    func clearingInputThenRecognizingRefreshesStaleEnabledService() async throws {
        try await withAppendOCRTestConfig(appendMode: false) {
            let testUUID = "test-clear-ocr-refresh-\(UUID().uuidString)"
            let original = SessionTestTranslationService(type: .customOpenAI, uuid: testUUID)
            let session = QuerySession(windowType: .none, services: [original])
            let originalRow = try #require(session.results.rows.first)
            let serviceID = original.serviceTypeWithUniqueIdentifier()

            session.recognize(makePlanTestImage("First line"), action: .ocrQuery, autoQuery: false)
            session.updateService(serviceID, autoQuery: true)
            session.clear()

            var isLoading = false
            var finished = false
            session.onLoading = { loading in
                isLoading = loading
                if !loading { finished = true }
            }
            session.recognize(makePlanTestImage("Fresh line"), action: .ocrQuery, autoQuery: false)

            let refreshedRow = try #require(session.results.rows.first)
            #expect(refreshedRow !== originalRow)
            #expect(refreshedRow.service is CustomOpenAIService)

            try await waitForCondition(iterations: 3000) { finished && !isLoading }
            try? await Task.sleep(for: .milliseconds(100))
            #expect(session.model.inputText.contains("Fresh"))
            #expect(!refreshedRow.isExpanded)
            #expect(refreshedRow.result.queryText.isEmpty)
        }
    }

    @Test("Selection append rejects app URLs while preserving prior input and allowing manual web URL expansion")
    func selectionAppendRejectsAppURLsWhileAllowingWebURL() async throws {
        try await AppendModeTestLock.shared.withLock {
            let config = AppConfiguration.shared
            let prevAppend = config.enableAppendMode
            let prevAutoSelect = config.autoQuerySelectedText
            let prevPinOnDisplay = config.pinWindowWhenDisplayed
            let prevAutoCopy = config.autoCopySelectedText
            let prevRecords = config.enableQueryRecords
            config.enableAppendMode = true
            config.autoQuerySelectedText = true
            config.pinWindowWhenDisplayed = false
            config.autoCopySelectedText = false
            config.enableQueryRecords = false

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
                config.enableQueryRecords = prevRecords
            }

            let autoService = SessionTestTranslationService(type: .youdao, autoQuery: true)
            let manualService = SessionTestTranslationService(type: .apple, autoQuery: false)
            controller.session.results.install([autoService, manualService])
            let autoRow = try #require(controller.session.results.rows.first)
            let manualRow = try #require(controller.session.results.rows.last)

            window.isPinned = true
            controller.session.start("Hello", action: .autoSelectQuery)
            try await waitForCondition(iterations: 3000) { autoService.recordedRequests.count == 1 }
            #expect(autoRow.result.translatedText == "[English] Hello")

            QueryWindowManager.shared.showFloating(
                .fixed,
                queryText: "easydict://query?text=secret",
                autoQuery: true,
                actionType: .autoSelectQuery
            )
            QueryWindowManager.shared.showFloating(
                .fixed,
                queryText: "easydictd://query?text=debug",
                autoQuery: true,
                actionType: .shortcutQuery
            )
            try? await Task.sleep(for: .milliseconds(100))
            #expect(controller.session.model.inputText == "Hello")
            #expect(autoRow.result.translatedText == "[English] Hello")
            #expect(autoService.recordedRequests.count == 1)

            QueryWindowManager.shared.showFloating(
                .fixed,
                queryText: "easydict://query?text=manual",
                autoQuery: false,
                actionType: .autoSelectQuery
            )
            #expect(controller.session.model.inputText == "Hello")
            manualRow.toggle()
            try await waitForCondition(iterations: 3000) { manualService.recordedRequests.count == 1 }
            #expect(manualService.recordedRequests[0].text == "Hello")

            QueryWindowManager.shared.showFloating(
                .fixed,
                queryText: "https://example.com",
                autoQuery: false,
                actionType: .autoSelectQuery
            )
            try? await Task.sleep(for: .milliseconds(100))
            #expect(controller.session.model.inputText == "Hello\nhttps://example.com")
            #expect(autoService.recordedRequests.count == 1)

            manualRow.isExpanded = true
            manualRow.onToggle?()
            try await waitForCondition(iterations: 3000) { manualService.recordedRequests.count == 2 }
            #expect(manualService.recordedRequests[1].text == "Hello\nhttps://example.com")
        }
    }

    @Test("OCR append rejects app URLs and restores prior results while allowing manual web URL expansion")
    func ocrAppendRejectsAppURLsAndRestoresPriorStateWhileAllowingWebURL() async throws {
        try await withAppendOCRTestConfig {
            let autoService = SessionTestTranslationService(type: .youdao, autoQuery: true)
            let manualService = SessionTestTranslationService(type: .apple, autoQuery: false)
            let session = QuerySession(windowType: .none, services: [autoService, manualService])
            let autoRow = try #require(session.results.rows.first)
            let manualRow = try #require(session.results.rows.last)

            session.start("Hello", action: .inputQuery)
            try await waitForCondition(iterations: 3000) { autoService.recordedRequests.count == 1 }
            #expect(autoRow.result.translatedText == "[English] Hello")

            var isLoading = false
            var finished = false
            session.onLoading = { loading in
                isLoading = loading
                if !loading { finished = true }
            }

            session.recognize(
                makePlanTestImage("easydict://query?text=secret", width: 960),
                action: .ocrQuery,
                autoQuery: true
            )
            try await waitForCondition(iterations: 3000) { finished && !isLoading }
            try? await Task.sleep(for: .milliseconds(100))
            #expect(session.model.inputText == "Hello")
            #expect(autoRow.result.translatedText == "[English] Hello")
            #expect(autoService.recordedRequests.count == 1)
            #expect(manualService.recordedRequests.isEmpty)

            finished = false
            session.recognize(
                makePlanTestImage("easydict: //query?text=hello", width: 960),
                action: .ocrQuery,
                autoQuery: true
            )
            try await waitForCondition(iterations: 3000) { finished && !isLoading }
            try? await Task.sleep(for: .milliseconds(100))
            #expect(session.model.inputText == "Hello")
            #expect(autoRow.result.translatedText == "[English] Hello")
            #expect(autoService.recordedRequests.count == 1)
            #expect(manualService.recordedRequests.isEmpty)

            finished = false
            session.recognize(
                makePlanTestImage("easydictd://query?text=debug", width: 960),
                action: .ocrQuery,
                autoQuery: false
            )
            manualRow.isExpanded = true
            manualRow.onToggle?()
            try await waitForCondition(iterations: 3000) {
                finished && !isLoading && manualService.recordedRequests.count == 1
            }
            #expect(session.model.inputText == "Hello")
            #expect(autoRow.result.translatedText == "[English] Hello")
            #expect(manualService.recordedRequests[0].text == "Hello")
            #expect(autoService.recordedRequests.count == 1)

            finished = false
            session.recognize(
                makePlanTestImage("https://example.com", width: 720),
                action: .ocrQuery,
                autoQuery: false
            )
            try await waitForCondition(iterations: 3000) { finished && !isLoading }
            try? await Task.sleep(for: .milliseconds(100))
            #expect(session.model.inputText.hasPrefix("Hello\n"))
            #expect(session.model.inputText.contains("https://example.com"))
            #expect(autoService.recordedRequests.count == 1)

            manualRow.isExpanded = true
            manualRow.onToggle?()
            try await waitForCondition(iterations: 3000) { manualService.recordedRequests.count == 2 }
            #expect(manualService.recordedRequests[1].text.hasPrefix("Hello\n"))
            #expect(manualService.recordedRequests[1].text.contains("https://example.com"))
        }
    }

    @Test("Cancelling OCR with an edit replays a manual-only expansion once for the submitted text")
    func cancellingOCRWithEditReplaysManualExpansionOnce() async throws {
        try await withAppendOCRTestConfig {
            let manualService = SessionTestTranslationService(type: .apple, autoQuery: false)
            let session = QuerySession(windowType: .none, services: [manualService])
            let manualRow = try #require(session.results.rows.first)

            session.edit("Hello")
            session.recognize(makePlanTestImage("Second line"), action: .ocrQuery, autoQuery: true)
            manualRow.toggle()
            #expect(manualRow.isExpanded)
            #expect(manualService.recordedRequests.isEmpty)

            session.edit("Edited text")
            session.start("Edited text", action: .inputQuery)
            try await waitForCondition(iterations: 3000) { manualService.recordedRequests.count == 1 }
            #expect(manualService.recordedRequests[0].text == "Edited text")
            #expect(manualRow.isExpanded)

            session.start("Next text", action: .inputQuery)
            try? await Task.sleep(for: .milliseconds(100))
            #expect(manualService.recordedRequests.count == 1)
            #expect(!manualRow.isExpanded)
        }
    }

    @Test("Collapsing, clearing, or starting another query cancels a deferred manual-only expansion")
    func collapseClearOrNewQueryCancelsDeferredManualExpansion() async throws {
        try await withAppendOCRTestConfig {
            let manualService = SessionTestTranslationService(type: .apple, autoQuery: false)
            let session = QuerySession(windowType: .none, services: [manualService])
            let manualRow = try #require(session.results.rows.first)

            session.edit("Hello")
            session.recognize(makePlanTestImage("Second line"), action: .ocrQuery, autoQuery: true)
            manualRow.toggle()
            session.edit("Edited before collapse")
            manualRow.toggle()
            #expect(!manualRow.isExpanded)
            session.start("Edited before collapse", action: .inputQuery)
            try? await Task.sleep(for: .milliseconds(100))
            #expect(manualService.recordedRequests.isEmpty)

            session.edit("Hello")
            session.recognize(makePlanTestImage("Second line"), action: .ocrQuery, autoQuery: true)
            manualRow.toggle()
            session.edit("Edited before clear")
            session.clear()
            session.start("After clear", action: .inputQuery)
            try? await Task.sleep(for: .milliseconds(100))
            #expect(manualService.recordedRequests.isEmpty)

            session.edit("Hello")
            session.recognize(makePlanTestImage("Second line"), action: .ocrQuery, autoQuery: true)
            manualRow.toggle()
            session.edit("Edited before invoke")
            session.start("External query", action: .invokeQuery)
            try? await Task.sleep(for: .milliseconds(100))
            #expect(manualService.recordedRequests.isEmpty)
        }
    }

    @Test("OCR app URL check tolerates whitespace inside known app scheme separators without affecting regular text")
    func ocrAppURLToleratesSeparatorWhitespaceOnlyForAppSchemes() {
        let ocrAppURLs = [
            "easydict://query?text=hello",
            "easydict: //query?text=hello",
            "easydict ://query?text=hello",
            "easydict:/ /query?text=hello",
            "easydict : / /query?text=hello",
            "EasyDictD: //query?text=debug",
        ]
        for text in ocrAppURLs {
            #expect(QueryURL.isOCRAppURL(text))
        }
        #expect(!QueryURL.isAppURL("easydict: //query?text=hello"))
        #expect(!QueryURL.isAppURLInput("easydict: //query?text=hello"))

        let regularTexts = [
            "https://example.com",
            "https: //example.com",
            "easydict: hello",
            "easydict: /path/to/file",
            "Hello easydict: //query?text=hello",
            "easydict: a // b",
        ]
        for text in regularTexts {
            #expect(!QueryURL.isOCRAppURL(text))
        }
    }
}

// MARK: - AppendModeTestLock

@MainActor
final class AppendModeTestLock {
    // MARK: Internal

    static let shared = AppendModeTestLock()

    func withLock<T>(_ body: () async throws -> T) async rethrows -> T {
        if isLocked {
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }
        isLocked = true
        defer {
            if waiters.isEmpty {
                isLocked = false
            } else {
                waiters.removeFirst().resume()
            }
        }
        return try await body()
    }

    // MARK: Private

    private var isLocked = false
    private var waiters: [CheckedContinuation<(), Never>] = []
}

@MainActor
func withAppendOCRTestConfig(
    appendMode: Bool = true,
    editable: Bool? = nil,
    _ body: () async throws -> ()
) async throws {
    try await AppendModeTestLock.shared.withLock {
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
}
