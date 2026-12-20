//
//  OCRStreamingTests.swift
//  EasydictTests
//
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Defaults
@testable import Easydict
import ObjectiveC
import Testing

// MARK: - OCRStreamingTests

/// Exercises incremental OCR through the same request gate used by screenshot windows.
@MainActor
@Suite("OCR source streaming", .serialized, QueryStateIsolationTrait(), .tags(.unit))
struct OCRStreamingTests {
    // MARK: Internal

    @Test("Original text is available before recognition completes; final text stays authoritative")
    func incrementalSource() async throws {
        let model = await makeModel(), manager = DetectManager(model: model), service = ControlledOCRService()
        var previews: [String] = [], finished = false
        manager.ocrAndDetectText(using: service, progress: { previews.append($0) }) { _, error in
            #expect(error == nil); finished = true
        }
        try await waitUntil { service.started }
        service.emit("The signal ")
        try await waitUntil { previews.count == 1 }
        #expect(!finished && model.inputText == "The signal ")
        service.emit(#"\(x_j^2\)"#)
        service.finish(#"The signal \(x_j^2\)."#)
        try await waitUntil { finished }
        #expect(model.inputText == #"The signal \(x_j^2\)."# && model.detectedLanguage == .english)
        service.emit("late"); await settle()
        #expect(model.inputText == #"The signal \(x_j^2\)."#)
    }

    @Test("Edits, clearing, image replacement, action and language changes reject queued deltas", arguments: [
        "typing", "clear", "image", "action", "language", "model",
    ])
    func changedInputWins(change: String) async throws {
        let model = await makeModel(), manager = DetectManager(model: model), service = ControlledOCRService()
        var previews: [String] = [], finished = false
        manager.ocrAndDetectText(using: service, progress: { previews.append($0) }) { _, _ in finished = true }
        try await waitUntil { service.started }
        service.emit("first")
        try await waitUntil { !previews.isEmpty }
        switch change {
        case "typing": model.inputText = "my edit"
        case "clear": model.inputText = ""; model.ocrImage = nil; manager.cancelOCR()
        case "image": model.ocrImage = NSImage(size: .init(width: 2, height: 2))
        case "action": model.actionType = .inputQuery
        case "language": model.userSourceLanguage = .japanese
        default: manager.queryModel = await makeModel()
        }
        let expected = manager.queryModel.inputText
        service.emit(" stale"); service.finish("stale final"); await settle()
        #expect(previews == ["first"] && manager.queryModel
            .inputText == expected && (!finished || change == "language"))
        manager.cancelOCR()
    }

    @Test("A newer screenshot keeps its own stream and completion")
    func replacementRequest() async throws {
        let model = await makeModel(), manager = DetectManager(model: model)
        let old = ControlledOCRService(), current = ControlledOCRService()
        var previews: [String] = [], oldFinished = false, currentFinished = false
        manager.ocrAndDetectText(using: old, progress: { previews.append($0) }) { _, _ in oldFinished = true }
        try await waitUntil { old.started }
        model.ocrImage = NSImage(size: .init(width: 3, height: 3))
        manager.ocrAndDetectText(using: current, progress: { previews.append($0) }) { _, _ in currentFinished = true }
        try await waitUntil { current.started }
        old.emit("old text"); current.emit("new text")
        try await waitUntil { !previews.isEmpty }
        old.finish("old final"); current.finish("new final")
        try await waitUntil { currentFinished }
        #expect(previews == ["new text"] && !oldFinished && model.inputText == "new final")
    }

    @Test("A stream error preserves visible partial text and reports failure")
    func failedStream() async throws {
        let model = await makeModel(), manager = DetectManager(model: model), service = ControlledOCRService()
        var finished = false
        manager
            .ocrAndDetectText(using: service, progress: { _ in }) { _, error in #expect(error != nil); finished = true }
        try await waitUntil { service.started }
        service.emit("partial")
        try await waitUntil { model.inputText == "partial" }
        service.fail()
        try await waitUntil { finished }
        #expect(model.inputText == "partial")
    }

    @Test("Ordinary OCR still completes once without intermediate previews")
    func ordinaryOCR() async throws {
        let model = await makeModel(), manager = DetectManager(model: model)
        var previews: [String] = [], finished = false
        manager.ocrAndDetectText(using: SingleResultOCRService(), progress: { previews.append($0) }) { _, error in
            #expect(error == nil); finished = true
        }
        try await waitUntil { finished }
        #expect(previews.isEmpty && model.inputText == "ordinary OCR")
    }

    @Test("Closed original formulas render while later formulas are incomplete, preserving source and manual editing")
    func originalFormulaPreviewDuringStream() async throws {
        let configuration = MyConfiguration.shared, originalPreference = configuration.enableMarkdownRendering
        configuration.enableMarkdownRendering = true
        defer { configuration.enableMarkdownRendering = originalPreference }
        let viewType = try #require(NSClassFromString("EZQueryView") as? NSView.Type)
        let view = viewType.init(frame: NSRect(x: 0, y: 0, width: 600, height: 260))
        let model = await makeModel()
        func display(_ source: String) {
            model.inputText = source
            view.setValue(model, forKey: "queryModel")
            view.perform(NSSelectorFromString("enableStreamingFormulaPreview"))
        }
        func visible() throws -> NSTextView { try #require(view.value(forKey: "visibleTextView") as? NSTextView) }

        display("# Signal")
        view.perform(NSSelectorFromString("toggleFormulaPreview:"), with: nil)
        view.perform(NSSelectorFromString("toggleFormulaPreview:"), with: nil)
        display(#"# Signal \(x_j^2\)"#)
        #expect(try mathCount(visible()) == 0 && visible().string == #"# Signal \(x_j^2\)"#)
        try attachView(view, named: "manual-source-before-first-equation.png")

        view.perform(NSSelectorFromString("resetFormulaPreview"))
        let first = #"First \(x_j^2\)."#
        display(first + "\n\n" + #"\[\frac{1}{"#)
        #expect(try mathCount(visible()) == 1 && visible().string.contains(#"\frac{1}{"#))

        let completed = first + "\n\n" + #"\[\frac{1}{2}\]"# + "\n\nLater words keep arriving"
        display(completed)
        #expect(try mathCount(visible()) == 2 && view.value(forKey: "copiedText") as? String == completed)
        try attachView(view, named: "closed-formulas-during-stream.png")

        view.perform(NSSelectorFromString("toggleFormulaPreview:"), with: nil)
        display(completed + " and more")
        #expect(try mathCount(visible()) == 0 && visible().string == completed + " and more")
        view.perform(NSSelectorFromString("resetFormulaPreview"))
        display(first)
        #expect(try mathCount(visible()) == 1)
    }

    @Test("Leading whitespace does not replace the original source before content arrives")
    func leadingWhitespace() async throws {
        let model = await makeModel(); model.inputText = "previous text"
        let manager = DetectManager(model: model), service = ControlledOCRService()
        var previews: [String] = [], finished = false
        manager.ocrAndDetectText(using: service, progress: { previews.append($0) }) { _, _ in finished = true }
        try await waitUntil { service.started }
        service.emit(" \n"); await settle()
        #expect(previews.isEmpty && model.inputText == "previous text")
        service.emit("new text")
        try await waitUntil { !previews.isEmpty }
        service.finish("new text")
        try await waitUntil { finished }
        #expect(model.inputText == "new text")
    }

    @Test("Selected text cancels pending screenshot loading and rejects late OCR output")
    func selectedTextReplacesPendingOCR() async throws {
        let controller = try await makeController()
        let view = try #require(controller.perform(NSSelectorFromString("createQueryView"))?
            .takeUnretainedValue() as? NSView)
        controller.setValue(view, forKey: "queryView")
        let model = try #require(controller.value(forKey: "queryModel") as? QueryModel)
        model.ocrImage = NSImage(size: .init(width: 2, height: 2)); model.actionType = .ocrQuery
        view.setValue(model, forKey: "queryModel")
        let manager = try #require(controller.value(forKey: "detectManager") as? DetectManager),
            service = ControlledOCRService()
        var completed = false
        manager.ocrAndDetectText(using: service, progress: { _ in }) { _, _ in completed = true }
        try await waitUntil { service.started }

        let loading = NSSelectorFromString("startLoadingAnimation:")
        typealias Loading = @convention(c) (AnyObject, Selector, Bool) -> ()
        unsafeBitCast(view.method(for: loading), to: Loading.self)(view, loading, true)
        let indicator = try #require(view.value(forKey: "loadingAnimationView") as? NSView)
        #expect(indicator.value(forKey: "isLoading") as? Bool == true)

        controller.perform(
            NSSelectorFromString("updateQueryTextAndParagraphStyle:actionType:"),
            with: "Replacement selected text", with: ActionType.autoSelectQuery.rawValue
        )
        #expect(indicator.value(forKey: "isLoading") as? Bool == false && model.ocrImage == nil && model
            .inputText == "Replacement selected text")
        service.emit("stale source"); service.finish("stale final"); await settle()
        #expect(!completed && model.inputText == "Replacement selected text" && indicator
            .value(forKey: "isLoading") as? Bool == false)
        controller.perform(NSSelectorFromString("cancelAutoQuery"))
    }

    @Test("Explicit screenshot retries translate even with automatic OCR queries disabled")
    func explicitRetryOverridesAutoQueryPreference() async throws {
        let config = MyConfiguration.shared, original = config.autoQueryOCRText
        config.autoQueryOCRText = false
        defer { config.autoQueryOCRText = original }
        let base: AnyClass = try #require(NSClassFromString("EZBaseQueryViewController"))
        let subclass: AnyClass = try #require(objc_allocateClassPair(
            base,
            "OCRRetryProbe_" + UUID().uuidString.replacingOccurrences(of: "-", with: ""),
            0
        ))
        let selector = NSSelectorFromString("startOCRImage:actionType:autoQuery:captureScreen:capturePoint:historySession:")
        let originalMethod = try #require(class_getInstanceMethod(base, selector))
        var didStart = false, shouldTranslate = false, retriedImage: NSImage?
        typealias RetryCapture = @convention(block) (NSObject, NSImage, NSString, Bool, NSScreen?, CGPoint, NSObject?) -> ()
        let capture: RetryCapture = { _, image, _, autoQuery, _, _, _ in
            didStart = true; shouldTranslate = autoQuery; retriedImage = image
        }
        let implementation = imp_implementationWithBlock(capture)
        try #require(class_addMethod(subclass, selector, implementation, method_getTypeEncoding(originalMethod)))
        objc_registerClassPair(subclass)
        let controller = try await makeController(type: subclass)
        defer { object_setClass(controller, base); objc_disposeClassPair(subclass); imp_removeBlock(implementation) }

        let model = try #require(controller.value(forKey: "queryModel") as? QueryModel)
        let image = NSImage(size: .init(width: 2, height: 2))
        model.ocrImage = image; model.actionType = .ocrQuery; model.inputText = "Previously recognized source"
        controller.perform(NSSelectorFromString("retryQueryWithLanguage:"), with: Language.english.rawValue)
        try await waitUntil { didStart }
        #expect(shouldTranslate && retriedImage === image && !config.autoQueryOCRText)
    }

    @Test("History keeps the partial translation and retry state after a combined OCR failure")
    func historyKeepsPartialTranslationAfterFailure() throws {
        let model = QueryModel(observeDefaults: false)
        model.actionType = .ocrQuery
        model.inputText = "Recognized source"
        model.userSourceLanguage = .english
        model.userTargetLanguage = .simplifiedChinese

        let result = QueryResult()
        result.queryText = model.queryText
        result.serviceTypeWithUniqueIdentifier = "ocr-translation"
        result.isShowing = true
        result.translatedResults = ["部分译文"]
        result.error = QueryError(type: .noResult)
        result.isCombinedOCRFailure = true

        let entry = QueryHistoryEntry(queryModel: model)
        entry.storeResult(result)
        let restored = try #require(entry.result(forService: result.serviceTypeWithUniqueIdentifier))
        #expect(restored.isShowing)
        #expect(restored.isCombinedOCRFailure)
        #expect(restored.translatedText == "部分译文")
        #expect(restored.error?.type == .noResult)
        #expect(!restored.isWarningErrorType)
    }

    @Test("Stopping a stream saves its partial text to the entry that started it")
    func historyKeepsStoppedTranslation() throws {
        let model = QueryModel(observeDefaults: false)
        model.inputText = "Recognized source"
        model.userSourceLanguage = .english
        model.userTargetLanguage = .simplifiedChinese

        let entry = QueryHistoryEntry(queryModel: model)
        let result = QueryResult()
        let serviceIdentifier = "ocr-translation"
        result.queryModel = model
        result.queryText = model.queryText
        result.serviceTypeWithUniqueIdentifier = serviceIdentifier
        result.isShowing = true
        result.isStreamFinished = false
        result.translatedResults = ["部分译文"]
        result.didStopBlock = entry.storeResult
        var stopped = false
        model.setStop({ stopped = true }, serviceType: serviceIdentifier)

        entry.storeResult(result)
        #expect(entry.result(forService: serviceIdentifier) == nil)

        model.inputText = "New draft"
        result.stopQuery()

        let restored = try #require(entry.result(forService: serviceIdentifier))
        #expect(stopped && restored.isStreamFinished && restored.isShowing)
        #expect(restored.queryText == "Recognized source" && restored.translatedText == "部分译文")
    }

    @Test("Changing a stream model makes its saved translation incompatible")
    func historyRejectsResultsForDifferentModel() throws {
        let service = CodexService()
        service.uuid = UUID().uuidString
        defer { Defaults.reset(service.modelKey) }
        service.model = ""

        let model = QueryModel(observeDefaults: false)
        model.inputText = "Recognized source"
        let entry = QueryHistoryEntry(queryModel: model)
        let result = QueryResult()
        result.serviceTypeWithUniqueIdentifier = service.serviceTypeWithUniqueIdentifier()
        result.queryText = model.queryText
        result.translatedResults = ["译文"]
        result.requestedModelIdentifier = service.model
        entry.storeResult(result)

        let restored = try #require(entry.result(forService: result.serviceTypeWithUniqueIdentifier))
        #expect(restored.canRestore(for: service))
        service.model = "gpt-5.4"
        #expect(!restored.canRestore(for: service))
        service.model = ""
        #expect(restored.canRestore(for: service))
    }

    @Test("History keeps the normalized OCR text when the newline preference changes")
    func historyKeepsNormalizedQueryText() throws {
        let originalPreference = Defaults[.replaceNewlineWithSpace]
        defer { Defaults[.replaceNewlineWithSpace] = originalPreference }

        let input = " First line\nSecond line "
        Defaults[.replaceNewlineWithSpace] = false
        let model = QueryModel(observeDefaults: false)
        model.inputText = input
        #expect(model.queryText == "First line\nSecond line")

        let result = QueryResult()
        result.queryText = model.queryText
        result.translatedResults = ["第一行\n第二行"]
        let entry = QueryHistoryEntry(queryModel: model)
        entry.storeResult(result)

        Defaults[.replaceNewlineWithSpace] = true
        let restored = entry.makeQueryModel()
        #expect(restored.inputText == input)
        restored.inputText = input
        let cached = try #require(entry.result(forService: result.serviceTypeWithUniqueIdentifier))
        #expect(restored.queryText == cached.queryText)

        let copy = try #require(restored.copy(with: nil) as? QueryModel)
        #expect(copy.queryText == cached.queryText)
        restored.inputText = "Edited first line\nEdited second line"
        #expect(restored.queryText == "Edited first line Edited second line")
    }

    @Test("Queries made with recording off cannot be recalled after re-enabling it")
    func historyDisablesNewEntriesWhileRecordingIsOff() async throws {
        try await withHistoryController { controller, storage in
            let originalCount = storage.queryCount
            let recordedText = "Record this query \(UUID().uuidString)"
            controller.startQueryText(recordedText, actionType: .inputQuery)
            try await waitUntil { storage.queryCount == originalCount + 1 }
            let recordedHistory = Defaults[.queryHistory]
            try #require(recordedHistory.contains { $0.queryText == recordedText })

            Defaults[.enableQueryRecords] = false
            controller.startQueryText("Do not record this query", actionType: .inputQuery)
            try await waitUntil { storage.queryCount == originalCount + 2 }
            try #require(storage.queryCount == originalCount + 2)
            #expect(Defaults[.queryHistory] == recordedHistory)
            controller.clearInput()
            #expect(!controller.showPreviousQuery())

            Defaults[.enableQueryRecords] = true
            try #require(controller.showPreviousQuery())
            #expect(controller.inputText == recordedText)
            #expect(!controller.showNextQuery())
        }
    }

    @Test("Changing the target after history restoration keeps the corrected Auto source")
    func historyKeepsCorrectedAutoSourceOnRetry() {
        let originalNewlinePreference = Defaults[.replaceNewlineWithSpace]
        defer { Defaults[.replaceNewlineWithSpace] = originalNewlinePreference }
        Defaults[.replaceNewlineWithSpace] = true
        let model = QueryModel(observeDefaults: false)
        model.inputText = "  Bonjour\nle monde  "
        #expect(model.queryText == "Bonjour le monde")
        model.detectedLanguage = .english
        model.storeSourceLanguageCorrection(.french)
        model.specifiedTextLanguageDict["Another query"] = Language.german.rawValue
        model.detectedLanguage = .french
        let entry = QueryHistoryEntry(queryModel: model)

        model.inputText = "Another query"
        let restored = entry.makeQueryModel()
        #expect(restored.userSourceLanguage == .auto && restored.queryFromLanguage == .french)
        #expect(restored.specifiedTextLanguageDict["Another query"] == nil)

        // Changing the target resets detection before retrying the same query.
        restored.userTargetLanguage = .japanese
        restored.detectedLanguage = .auto
        restored.needDetectLanguage = true
        #expect(restored.queryFromLanguage == .french && !restored.needDetectLanguage)
        #expect(restored.queryTargetLanguage == .japanese)
    }

    @Test("History keeps the saved Auto target across service requests")
    func historyKeepsAutoTargetAcrossServiceRequests() async throws {
        let originalFirst = Defaults[.firstLanguage], originalSecond = Defaults[.secondLanguage]
        defer {
            Defaults[.firstLanguage] = originalFirst
            Defaults[.secondLanguage] = originalSecond
        }

        Defaults[.firstLanguage] = .simplifiedChinese
        Defaults[.secondLanguage] = .traditionalChinese
        let input = "  开门  "
        let model = QueryModel(observeDefaults: false)
        model.inputText = input
        model.userSourceLanguage = .simplifiedChinese
        let entry = QueryHistoryEntry(queryModel: model)

        Defaults[.secondLanguage] = .english
        let restored = entry.makeQueryModel()
        #expect(restored.userTargetLanguage == .auto)
        let services: [QueryService] = [AppleService(), DeepLService()]
        for service in services {
            // Both services handle this language pair locally in prehandle.
            try #require(restored.queryTargetLanguage == .traditionalChinese)
            var results: [QueryResult] = []
            for try await result in service.startQueryStream(restored) {
                results.append(result)
            }
            let result = try #require(results.first)
            #expect(result.to == .traditionalChinese && result.translatedText == "開門")
            #expect(restored.inputText == input)
        }

        restored.inputText = "编辑"
        #expect(restored.queryTargetLanguage == .english)
    }

    @Test("Screenshot favorites keep the displayed result languages after another window changes selectors")
    func favoriteKeepsCapturedLanguages() async throws {
        let first = try await makeController(), second = try await makeController()
        let originalFavorites = Defaults[.favorites], originalFrom = Defaults[.queryFromLanguage],
            originalTo = Defaults[.queryToLanguage]
        let originalEnableQueryRecords = Defaults[.enableQueryRecords]
        defer {
            Defaults[.favorites] = originalFavorites; Defaults[.queryFromLanguage] =
                originalFrom; Defaults[.queryToLanguage] = originalTo
            Defaults[.enableQueryRecords] = originalEnableQueryRecords
        }
        Defaults[.enableQueryRecords] = true
        let model = try #require(first.value(forKey: "queryModel") as? QueryModel)
        let source = #"Favorite regression \(x_j^2\) "# + UUID().uuidString
        model.inputText = source; model.actionType = .ocrQuery
        let service = SingleResultOCRService(), result = QueryResult()
        result.queryText = model.queryText; result.from = .english; result.to = .simplifiedChinese
        result.translatedResults = [#"收藏回归 \(x_j^2\)"#]; service.result = result
        first.setValue(service, forKey: "firstService")

        Defaults[.queryFromLanguage] = .french; Defaults[.queryToLanguage] = .german
        let secondModel = try #require(second.value(forKey: "queryModel") as? QueryModel)
        try await waitUntil { model.userSourceLanguage == .french && secondModel.userTargetLanguage == .german }

        let windowType = try #require(NSClassFromString("EZBaseQueryWindow") as? NSWindow.Type)
        let window = windowType.init(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setValue(first, forKey: "queryViewController")
        let titleType = try #require(NSClassFromString("EZTitlebar") as? NSView.Type)
        let titlebar = titleType.init(frame: NSRect(x: 0, y: 0, width: 600, height: 30))
        window.contentView?.addSubview(titlebar)
        titlebar.perform(NSSelectorFromString("addFavoriteIfNeeded"))

        let saved = try #require(Defaults[.favorites].first { $0.queryText == source })
        #expect(saved.queryFromLanguage == .english && saved.queryToLanguage == .simplifiedChinese && saved
            .translatedResult == result.translatedText)
        model.inputText = "Unrelated new source"
        #expect(first.perform(NSSelectorFromString("firstTranslatedResult"))?.takeUnretainedValue() == nil)
    }

    // MARK: Private

    private func mathCount(_ textView: NSTextView) -> Int {
        var count = 0
        textView.textStorage?.enumerateAttribute(
            .attachment,
            in: NSRange(location: 0, length: textView.string.utf16.count)
        ) { value, _, _ in
            if value is NSTextAttachment { count += 1 }
        }
        return count
    }

    private func attachView(_ view: NSView, named name: String) throws {
        view.layoutSubtreeIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        Attachment.record(try #require(bitmap.representation(using: .png, properties: [:])), named: name)
    }

    private func makeController(type: AnyClass? = nil) async throws -> NSViewController {
        let controllerType = try #require((type ?? NSClassFromString("EZBaseQueryViewController")) as? NSViewController
            .Type)
        let controller = controllerType.init(nibName: nil, bundle: nil), model = await makeModel()
        controller.setValue(model, forKey: "queryModel")
        controller.setValue(DetectManager(model: model), forKey: "detectManager")
        controller.setValue(MyConfiguration.shared, forKey: "config")
        controller.setValue([], forKey: "services")
        return controller
    }

    private func makeModel() async -> QueryModel {
        let model = QueryModel()
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        model.userSourceLanguage = .english; model.userTargetLanguage = .simplifiedChinese
        model.actionType = .ocrQuery; model.ocrImage = NSImage(size: .init(width: 1, height: 1))
        return model
    }

    private func withHistoryController(
        serviceTypes: [String] = [],
        _ run: (EZBaseQueryViewController, LocalStorage) async throws -> ()
    ) async rethrows {
        let storage = LocalStorage.shared()
        let originalServices = storage.allServiceTypes(.fixed)
        let originalCount = storage.queryCount, originalCharacterCount = storage.queryCharacterCount
        let originalRecording = Defaults[.enableQueryRecords], originalHistory = Defaults[.queryHistory]
        let originalDetection = Defaults[.languageDetectOptimize]
        defer {
            storage.setAllServiceTypes(originalServices, windowType: .fixed)
            storage.queryCount = originalCount
            storage.queryCharacterCount = originalCharacterCount
            Defaults[.enableQueryRecords] = originalRecording
            Defaults[.queryHistory] = originalHistory
            Defaults[.languageDetectOptimize] = originalDetection
        }

        // Use the normal query path with only the services selected by the test.
        storage.setAllServiceTypes(serviceTypes, windowType: .fixed)
        Defaults[.languageDetectOptimize] = .none
        Defaults[.enableQueryRecords] = true
        try await run(EZBaseQueryViewController(windowType: .fixed), storage)
    }

    private func waitUntil(timeout: TimeInterval = 3, _ condition: () -> Bool) async throws {
        let limit = Date().addingTimeInterval(timeout)
        while !condition(), Date() < limit { try await Task.sleep(for: .milliseconds(5)) }
        #expect(condition())
    }

    private func settle() async { try? await Task.sleep(for: .milliseconds(100)) }
}

// MARK: - History navigation

extension OCRStreamingTests {
    @Test("History restores cached results with the latest spelling of equivalent query text")
    func historyMatchesCanonicalQuerySpelling() throws {
        let model = QueryModel(observeDefaults: false)
        model.userSourceLanguage = .english
        model.userTargetLanguage = .simplifiedChinese
        model.inputText = "Read café today"
        let previousQuery = model.queryText
        let entry = QueryHistoryEntry(queryModel: model)
        let previousResult = QueryResult()
        previousResult.serviceTypeWithUniqueIdentifier = "previous-service"
        previousResult.queryText = previousQuery
        previousResult.translatedResults = ["上一条译文"]
        entry.storeResult(previousResult)

        let latestInput = " Read cafe\u{0301} today "
        model.inputText = latestInput
        let latestQuery = model.queryText
        try #require(previousQuery == latestQuery)
        try #require(!previousQuery.utf16.elementsEqual(latestQuery.utf16))
        try #require(entry.refreshInputIfMatching(model))
        let latestResult = QueryResult()
        latestResult.serviceTypeWithUniqueIdentifier = "latest-service"
        latestResult.queryText = latestQuery
        latestResult.translatedResults = ["最新译文"]
        entry.storeResult(latestResult)

        let restored = entry.makeQueryModel()
        let cachedPrevious = try #require(entry.result(forService: previousResult.serviceTypeWithUniqueIdentifier))
        let cachedLatest = try #require(entry.result(forService: latestResult.serviceTypeWithUniqueIdentifier))
        #expect(restored.inputText.utf16.elementsEqual(latestInput.utf16))
        #expect(restored.queryText.utf16.elementsEqual(latestQuery.utf16))
        #expect(cachedPrevious.queryText.utf16.elementsEqual(restored.queryText.utf16))
        #expect(cachedLatest.queryText.utf16.elementsEqual(restored.queryText.utf16))
        #expect(cachedPrevious.translatedText == "上一条译文")
        #expect(cachedLatest.translatedText == "最新译文")
        #expect(previousResult.queryText.utf16.elementsEqual(previousQuery.utf16))
    }

    @Test("Previous restores the latest query after unsubmitted input and titlebar edits")
    func historyRecallsLastQueryAfterUnsubmittedTextEdits() async throws {
        let inputVisible = windowConfigurationKey(.inputFieldCellVisible, windowType: .fixed, defaultValue: true)
        let originalVisibility = Defaults[inputVisible]
        let originalAutoQuery = Defaults[.autoQueryWhenTextChanged], originalNewline = Defaults[.replaceNewlineWithSpace]
        defer {
            Defaults[inputVisible] = originalVisibility
            Defaults[.autoQueryWhenTextChanged] = originalAutoQuery
            Defaults[.replaceNewlineWithSpace] = originalNewline
        }
        Defaults[inputVisible] = true
        Defaults[.autoQueryWhenTextChanged] = false
        Defaults[.replaceNewlineWithSpace] = false

        try await withHistoryController { controller, storage in
            controller.view.layoutSubtreeIfNeeded()
            let originalCount = storage.queryCount
            let identifier = UUID().uuidString
            let recordedText = "Last submitted query\n\(identifier)"
            controller.startQueryText(recordedText, actionType: .inputQuery)
            try await waitUntil { storage.queryCount == originalCount + 1 }
            let recordedHistory = Defaults[.queryHistory]
            try #require(recordedHistory.contains { $0.queryText == recordedText })
            #expect(!controller.showPreviousQuery())

            let scrollViews = controller.view.subviews.compactMap { $0 as? NSScrollView }
            let scrollView = try #require(scrollViews.first)
            let table = try #require(scrollView.documentView as? NSTableView)
            let inputCell = try #require(table.view(atColumn: 0, row: 0, makeIfNecessary: true))
            let editors = inputCell.subviews.compactMap {
                ($0 as? NSScrollView)?.documentView as? NSTextView
            }
            let editor = try #require(editors.first)
            try #require(editor.string == recordedText)
            let draft = "Unsubmitted replacement"
            // The text view's replace-selection paste updates the string before this edit notification.
            editor.string = draft
            editor.didChangeText()
            try #require(controller.inputText == draft)

            try #require(controller.showPreviousQuery())
            #expect(controller.inputText == recordedText)
            controller.receiveTitlebarAction(.removeCommentBlockSymbols)
            #expect(controller.inputText == recordedText && !controller.showPreviousQuery())
            controller.receiveTitlebarAction(.replaceNewlineWithSpace)
            try #require(controller.inputText == "Last submitted query \(identifier)")
            try #require(controller.showPreviousQuery())
            #expect(controller.inputText == recordedText)
            #expect(!controller.showPreviousQuery() && !controller.showNextQuery())
            #expect(storage.queryCount == originalCount + 1)
            #expect(Defaults[.queryHistory] == recordedHistory)
        }
    }

    @Test("Deleting one history record removes it from both navigation directions")
    func historySkipsIndividuallyDeletedRecord() async throws {
        try await withHistoryController { controller, storage in
            let originalCount = storage.queryCount
            let identifier = UUID().uuidString
            let first = "First query \(identifier)"
            let removed = "Deleted café query \(identifier)"
            let equivalent = "Deleted cafe\u{0301} query \(identifier)"
            let last = "Last query \(identifier)"
            // Separate the equivalent spellings so both can be present in window history.
            for (index, text) in [removed, first, equivalent, last].enumerated() {
                controller.startQueryText(text, actionType: .inputQuery)
                try await waitUntil { storage.queryCount == originalCount + index + 1 }
            }

            let matchingRecords = Defaults[.queryHistory].filter { $0.queryText == removed }
            #expect(matchingRecords.count == 1)
            let record = try #require(matchingRecords.first)
            #expect(record.queryText.utf16.elementsEqual(equivalent.utf16))
            QueryRecordManager.shared.removeRecord(id: record.id, from: .history)
            #expect(!Defaults[.queryHistory].contains { $0.queryText == removed })
            #expect(Defaults[.queryHistory].contains { $0.queryText == first })
            #expect(Defaults[.queryHistory].contains { $0.queryText == last })

            try #require(controller.showPreviousQuery())
            #expect(controller.inputText == first)
            #expect(!controller.showPreviousQuery())
            try #require(controller.showNextQuery())
            #expect(controller.inputText == last)
            #expect(!controller.showNextQuery())
        }
    }

    @Test("Deleting the displayed history record keeps both neighbors reachable")
    func historyKeepsDeletedCursorBetweenNeighbors() async throws {
        for goPrevious in [true, false] {
            try await withHistoryController { controller, storage in
                let originalCount = storage.queryCount
                let identifier = UUID().uuidString
                let first = "First query \(identifier)"
                let middle = "Middle query \(identifier)"
                let last = "Last query \(identifier)"
                for (index, text) in [first, middle, last].enumerated() {
                    controller.startQueryText(text, actionType: .inputQuery)
                    try await waitUntil { storage.queryCount == originalCount + index + 1 }
                }

                try #require(controller.showPreviousQuery())
                try #require(controller.inputText == middle)
                let record = try #require(Defaults[.queryHistory].first { $0.queryText == middle })
                QueryRecordManager.shared.removeRecord(id: record.id, from: .history)

                #expect(controller.canNavigateToPreviousQuery)
                #expect(controller.canNavigateToNextQuery)
                let moved = goPrevious ? controller.showPreviousQuery() : controller.showNextQuery()
                try #require(moved)
                #expect(controller.inputText == (goPrevious ? first : last))
            }
        }
    }

    @Test("Consecutive normalized matches restore the most recent original input")
    func historyDedupKeepsLatestRawInput() async throws {
        let originalPreference = Defaults[.replaceNewlineWithSpace]
        defer { Defaults[.replaceNewlineWithSpace] = originalPreference }
        Defaults[.replaceNewlineWithSpace] = true

        try await withHistoryController { controller, storage in
            let originalCount = storage.queryCount
            let spaced = "First sentence second sentence"
            let multiline = "First sentence\nsecond sentence"
            for (index, text) in [multiline, spaced, "Another sentence"].enumerated() {
                controller.startQueryText(text, actionType: .inputQuery)
                try await waitUntil { storage.queryCount == originalCount + index + 1 }
            }

            try #require(controller.showPreviousQuery())
            #expect(controller.inputText == spaced)
            #expect(!controller.showPreviousQuery())
            #expect(Defaults[.queryHistory].filter { $0.queryText == spaced }.count == 1)
        }
    }

    @Test("History restores a fallback service and lets it translate after a target change")
    func historyRestoresFallbackServiceForTargetChange() async throws {
        let defaults = UserDefaults.standard
        let windowType = EZWindowType.fixed
        let serviceTypes: [ServiceType] = [.deepL, .apple]
        let serviceKeys = serviceTypes.map { "kServiceInfoStorageKey-\($0.rawValue)-\(windowType.rawValue)" }
        let usageKey = "kQueryServiceRecordKey"
        let intelligenceKey = EZConstKey.constkey("IntelligentQueryMode", windowType: windowType)
        let originalServices = serviceKeys.map { defaults.object(forKey: $0) }
        let originalUsage = defaults.object(forKey: usageKey)
        let originalIntelligence = defaults.object(forKey: intelligenceKey)
        let originalSource = Defaults[.queryFromLanguage], originalTarget = Defaults[.queryToLanguage]
        let originalCopy = Defaults[.autoCopyFirstTranslatedText]
        defer {
            for (key, value) in zip(serviceKeys, originalServices) { defaults.set(value, forKey: key) }
            defaults.set(originalUsage, forKey: usageKey)
            defaults.set(originalIntelligence, forKey: intelligenceKey)
            Defaults[.queryFromLanguage] = originalSource
            Defaults[.queryToLanguage] = originalTarget
            Defaults[.autoCopyFirstTranslatedText] = originalCopy
        }
        defaults.set(false, forKey: intelligenceKey)
        Defaults[.queryFromLanguage] = .simplifiedChinese
        Defaults[.queryToLanguage] = .traditionalChinese
        Defaults[.autoCopyFirstTranslatedText] = false
        for type in serviceTypes {
            let config = QueryServiceConfiguration(type: type, windowType: windowType)
            LocalStorage.shared().setServiceInfo(config, windowType: windowType)
        }

        try await withHistoryController(serviceTypes: serviceTypes.map(\.rawValue)) { controller, storage in
            try #require(controller.services.first is DeepLService)
            var service = try #require(controller.services.last as? AppleService)
            let originalCount = storage.queryCount
            service.queryModel.userSourceLanguage = .simplifiedChinese
            service.queryModel.userTargetLanguage = .traditionalChinese
            // Both services handle this Chinese conversion locally.
            controller.startQueryText("开门", actionType: .inputQuery)
            try await waitUntil {
                storage.queryCount == originalCount + 1 && service.result?.translatedText == "開門"
                    && service.result?.isLoading == false && controller.firstTranslatedText() == "開門"
                    && controller.firstTranslatedResult()?.isLoading == false
            }
            controller.startQueryText("关门", actionType: .inputQuery)
            try await waitUntil {
                storage.queryCount == originalCount + 2 && service.result?.translatedText == "關門"
                    && service.result?.isLoading == false && controller.firstTranslatedText() == "關門"
                    && controller.firstTranslatedResult()?.isLoading == false
            }
            try #require(service.result.isShowing)
            // Match the result-arrow callback's expansion and persisted query state.
            service.result.isShowing = false
            service.enabledQuery = false

            storage.setServiceEnabled(false, serviceTypeId: ServiceType.deepL.rawValue, windowType: windowType)
            NotificationCenter.default.postServiceUpdateNotification(windowType: windowType)
            try #require(controller.services.count == 1)
            service = try #require(controller.services.first as? AppleService)
            try #require(controller.showPreviousQuery())
            try #require(service.result.isShowing && service.result.translatedText == "開門")
            #expect(controller.firstTranslatedResult() === service.result && controller.firstTranslatedText() == "開門")
            #expect(service.isQueryEnabled && !service.enabledQuery)

            service.queryModel.userTargetLanguage = .simplifiedChinese
            controller.startQueryText(controller.inputText, actionType: .inputQuery)
            try await waitUntil {
                service.result?.to == .simplifiedChinese && service.result?.translatedText == "开门"
                    && service.result?.isLoading == false
            }
            #expect(!service.enabledQuery)
            let stored = storage.serviceInfo(withType: .apple, serviceId: service.uuid, windowType: windowType)
            #expect(stored?.enabledQuery == false)

            controller.startQueryText("换个句子", actionType: .inputQuery)
            try await waitUntil { storage.queryCount == originalCount + 4 }
            #expect(!service.isQueryEnabled)
        }
    }

    @Test("Clearing history during OCR prevents late writes while leaving the query usable")
    func historyClearRejectsPendingOCR() async throws {
        let originalService = Defaults[.ocrServiceID], originalSource = Defaults[.queryFromLanguage]
        let originalCopy = Defaults[.autoCopyOCRText], originalFallback = Defaults[.enableYoudaoOCR]
        defer {
            Defaults[.ocrServiceID] = originalService
            Defaults[.queryFromLanguage] = originalSource
            Defaults[.autoCopyOCRText] = originalCopy
            Defaults[.enableYoudaoOCR] = originalFallback
        }
        Defaults[.ocrServiceID] = ServiceType.apple.rawValue
        Defaults[.queryFromLanguage] = .english
        Defaults[.autoCopyOCRText] = false
        Defaults[.enableYoudaoOCR] = false

        try await withHistoryController { controller, storage in
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            let originalCount = storage.queryCount
            let earlierText = "Query before clearing \(UUID().uuidString)"
            controller.startQueryText(earlierText, actionType: .inputQuery)
            try await waitUntil { storage.queryCount == originalCount + 1 }
            try #require(Defaults[.queryHistory].contains { $0.queryText == earlierText })

            let image = try NSImage.loadTestImage(named: "ocr-en-formula.png")
            controller.startOCRImage(image, actionType: .ocrQuery, autoQuery: true)
            try #require(storage.queryCount == originalCount + 1)
            QueryRecordManager.shared.clearAllRecords(for: .history)

            try await waitUntil(timeout: 15) { storage.queryCount == originalCount + 2 }
            try #require(storage.queryCount == originalCount + 2)
            #expect(controller.inputText.contains("EDLUNA-4736"))
            #expect(Defaults[.queryHistory].isEmpty)
            controller.clearInput()
            #expect(!controller.showPreviousQuery())

            let laterText = "Query after clearing \(UUID().uuidString)"
            controller.startQueryText(laterText, actionType: .inputQuery)
            try await waitUntil { storage.queryCount == originalCount + 3 }
            #expect(Defaults[.queryHistory].map(\.queryText) == [laterText])
            controller.clearInput()
            try #require(controller.showPreviousQuery())
            #expect(controller.inputText == laterText)
        }
    }
}

// MARK: - ControlledOCRService

private final class ControlledOCRService: QueryService {
    // MARK: Internal

    var started: Bool { lock.withLock { callback != nil } }

    override func ocr(
        _: NSImage,
        from _: Language,
        to _: Language,
        onDelta: @escaping @Sendable (String) -> ()
    ) async throws
        -> EZOCRResult? {
        try await withCheckedThrowingContinuation { continuation in
            lock.withLock { self.callback = onDelta; self.continuation = continuation }
        }
    }

    func emit(_ delta: String) { lock.withLock { callback }?(delta) }
    func finish(_ text: String) {
        let result = EZOCRResult(); result.mergedText = text; result.from = .english
        takeContinuation()?.resume(returning: result)
    }

    func fail() { takeContinuation()?.resume(throwing: CocoaError(.fileReadUnknown)) }

    // MARK: Private

    private let lock = NSLock()
    private var callback: (@Sendable (String) -> ())?
    private var continuation: CheckedContinuation<EZOCRResult?, Error>?

    private func takeContinuation() -> CheckedContinuation<EZOCRResult?, Error>? {
        lock.withLock { defer { continuation = nil }; return continuation }
    }
}

// MARK: - SingleResultOCRService

private final class SingleResultOCRService: QueryService {
    override func serviceType() -> ServiceType { .apple }
    override func ocr(_: NSImage, from _: Language, to _: Language) async throws -> EZOCRResult? {
        let result = EZOCRResult(); result.mergedText = "ordinary OCR"; result.from = .english; return result
    }
}
