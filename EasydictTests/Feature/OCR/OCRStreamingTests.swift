//
//  OCRStreamingTests.swift
//  EasydictTests
//
//  Created by BOXI CHEN on 2026/11/11.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Defaults
@testable import Easydict
import Testing

// MARK: - OCRStreamingTests

/// Exercises incremental OCR through the same request gate used by screenshot windows.
@MainActor
@Suite("OCR source streaming", .serialized, .tags(.unit))
struct OCRStreamingTests {
    // MARK: Internal

    @Test("Original text is available before recognition completes; final text stays authoritative")
    func incrementalSource() async throws {
        let model = await makeModel(), manager = OCRController(model: model), service = ControlledOCRService()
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
        let model = await makeModel(), manager = OCRController(model: model), service = ControlledOCRService()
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
        let model = await makeModel(), manager = OCRController(model: model)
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
        let model = await makeModel(), manager = OCRController(model: model), service = ControlledOCRService()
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
        let model = await makeModel(), manager = OCRController(model: model)
        var previews: [String] = [], finished = false
        manager.ocrAndDetectText(using: SingleResultOCRService(), progress: { previews.append($0) }) { _, error in
            #expect(error == nil); finished = true
        }
        try await waitUntil { finished }
        #expect(previews.isEmpty && model.inputText == "ordinary OCR")
    }

    @Test("Closed original formulas render while later formulas are incomplete, preserving source and manual editing")
    func originalFormulaPreviewDuringStream() async throws {
        let configuration = AppConfiguration.shared, originalPreference = configuration.enableMarkdownRendering
        configuration.enableMarkdownRendering = true
        defer { configuration.enableMarkdownRendering = originalPreference }
        let view = QueryInputView(frame: NSRect(x: 0, y: 0, width: 600, height: 260))
        let model = await makeModel()
        func display(_ source: String) {
            model.inputText = source
            view.queryModel = model
            view.enableStreamingFormulaPreview()
        }

        display("# Signal")
        view.toggleFormulaPreview()
        view.toggleFormulaPreview()
        display(#"# Signal \(x_j^2\)"#)
        #expect(mathCount(view.visibleTextView) == 0 && view.visibleTextView.string == #"# Signal \(x_j^2\)"#)
        try attachView(view, named: "manual-source-before-first-equation.png")

        view.resetFormulaPreview()
        let first = #"First \(x_j^2\)."#
        display(first + "\n\n" + #"\[\frac{1}{"#)
        #expect(mathCount(view.visibleTextView) == 1 && view.visibleTextView.string.contains(#"\frac{1}{"#))

        let completed = first + "\n\n" + #"\[\frac{1}{2}\]"# + "\n\nLater words keep arriving"
        display(completed)
        #expect(mathCount(view.visibleTextView) == 2 && view.textView.string == completed)
        try attachView(view, named: "closed-formulas-during-stream.png")

        view.toggleFormulaPreview()
        display(completed + " and more")
        #expect(mathCount(view.visibleTextView) == 0 && view.visibleTextView.string == completed + " and more")
        view.resetFormulaPreview()
        display(first)
        #expect(mathCount(view.visibleTextView) == 1)
    }

    @Test("Leading whitespace does not replace the original source before content arrives")
    func leadingWhitespace() async throws {
        let model = await makeModel(); model.inputText = "previous text"
        let manager = OCRController(model: model), service = ControlledOCRService()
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

    @Test(
        "Typing or selecting text cancels pending screenshot loading and rejects late OCR output",
        arguments: [false, true]
    )
    func replacementDuringOCR(typing: Bool) async throws {
        let session = QuerySession(windowType: .fixed, services: [])
        let controller = QueryViewController(session: session)
        let view = controller.table.input
        let model = session.model
        model.ocrImage = NSImage(size: .init(width: 2, height: 2))
        model.actionType = .ocrQuery
        let manager = session.ocr
        let service = ControlledOCRService()
        var completed = false
        manager.ocrAndDetectText(using: service, progress: { _ in }) { _, _ in completed = true }
        try await waitUntil { service.started }

        view.startLoadingAnimation(true)
        try #require(view.textView.isEditable)
        let replacement = "Replacement text"
        if typing {
            view.textView.insertText(replacement, replacementRange: view.textView.selectedRange())
        } else {
            controller.updateQueryTextAndParagraphStyle(replacement, actionType: .autoSelectQuery)
        }
        #expect(model.ocrImage == nil && model.inputText == replacement)
        service.emit("stale source"); service.finish("stale final"); await settle()
        #expect(!completed && model.inputText == replacement && view.textView.string == replacement)
        controller.cancelAutoQuery()
    }

    @Test("Screenshot favorites keep the displayed result languages after another window changes selectors")
    func favoriteKeepsCapturedLanguages() throws {
        let originalFavorites = Defaults[.favorites]
        let enabled = Defaults[.enableQueryRecords]
        defer {
            Defaults[.favorites] = originalFavorites
            Defaults[.enableQueryRecords] = enabled
        }
        Defaults[.enableQueryRecords] = true
        let model = QueryModel()
        model.inputText = #"Favorite regression \(x_j^2\) "# + UUID().uuidString
        model.actionType = .ocrQuery
        let result = QueryResult()
        result.queryText = model.queryText
        result.from = .english
        result.to = .simplifiedChinese
        result.translatedResults = [#"收藏回归 \(x_j^2\)"#]

        model.userSourceLanguage = .french
        model.userTargetLanguage = .german
        QueryRecordManager.shared.addFavorite(for: model, result: result)
        let saved = try #require(Defaults[.favorites].first { $0.queryText == model.queryText })
        #expect(saved.queryFromLanguage == "English" && saved.queryToLanguage == "Simplified-Chinese")
        #expect(saved.translatedResult == result.translatedText)

        model.inputText = "Unrelated new source " + UUID().uuidString
        QueryRecordManager.shared.addFavorite(for: model, result: result)
        let unrelated = try #require(Defaults[.favorites].first { $0.queryText == model.queryText })
        #expect(unrelated.translatedResult == nil)
    }

    @Test("Streaming OCR continues even when an initial preview matches a cached manual language")
    func streamingOCRNotCancelledByCachedPrefixLanguage() async throws {
        let model = await makeModel()
        model.userSourceLanguage = .auto
        model.ocrImage = nil
        model.inputText = "Hello"
        model.rememberSourceLanguage(.english)
        model.detectedLanguage = .english

        model.ocrImage = NSImage(size: .init(width: 2, height: 2))
        model.resetDetectedLanguage()
        let controller = OCRController(model: model)
        let service = ControlledOCRService()
        var finishedError: Error?
        var finished = false
        controller.ocrAndDetectText(using: service, progress: { _ in }) { _, error in
            finishedError = error
            finished = true
        }
        try await waitUntil { service.started }
        service.emit("Hello")
        try await waitUntil { model.inputText == "Hello" }
        #expect(model.detectedLanguage == .auto)
        service.emit(" world")
        service.finish("Hello world")
        try await waitUntil { finished }
        #expect(finishedError == nil)
        #expect(model.inputText == "Hello world")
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

    private func makeModel() async -> QueryModel {
        let model = QueryModel()
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        model.userSourceLanguage = .english; model.userTargetLanguage = .simplifiedChinese
        model.actionType = .ocrQuery; model.ocrImage = NSImage(size: .init(width: 1, height: 1))
        return model
    }
}

// MARK: - AppendModeOCRTests

@MainActor
@Suite("Append mode OCR", .serialized, .tags(.unit))
struct AppendModeOCRTests {
    @Test("Pending text detection callback is cancelled when entering appended OCR")
    func pendingTextDetectionInvalidatedWhenEnteringOCR() async throws {
        let config = AppConfiguration.shared
        let prevAppend = config.enableAppendMode
        let prevOCRService = Defaults[.ocrServiceID]
        let prevYoudaoOCR = Defaults[.enableYoudaoOCR]
        config.enableAppendMode = true
        Defaults[.enableYoudaoOCR] = false
        Defaults[.ocrServiceID] = ServiceType.apple.rawValue
        defer {
            config.enableAppendMode = prevAppend
            Defaults[.enableYoudaoOCR] = prevYoudaoOCR
            Defaults[.ocrServiceID] = prevOCRService
        }

        let session = QuerySession(windowType: .none, services: [])
        session.model.userSourceLanguage = .auto
        session.model.inputText = "Hello"

        var detectCompletionCalled = false
        session.detect {
            detectCompletionCalled = true
        }
        session.recognize(makeTextImage(""), action: .ocrQuery, autoQuery: false)
        await settle()
        #expect(!detectCompletionCalled)
        #expect(session.model.detectedLanguage == .auto)
        session.ocr.cancelOCR()
    }

    @Test("Empty appended OCR preserves prior results and restores full rollback state")
    func appendModeEmptyOCRPreservesResultsAndRestoresFullState() async throws {
        let config = AppConfiguration.shared
        let prevAppend = config.enableAppendMode
        let prevOCRService = Defaults[.ocrServiceID]
        let prevYoudaoOCR = Defaults[.enableYoudaoOCR]
        config.enableAppendMode = true
        Defaults[.enableYoudaoOCR] = false
        Defaults[.ocrServiceID] = ServiceType.apple.rawValue
        defer {
            config.enableAppendMode = prevAppend
            Defaults[.enableYoudaoOCR] = prevYoudaoOCR
            Defaults[.ocrServiceID] = prevOCRService
        }

        let session = QuerySession(windowType: .none, services: [AppleService()])
        let row = try #require(session.results.rows.first)
        session.model.userSourceLanguage = .auto
        session.model.actionType = .shortcutQuery
        session.model.inputText = "A\nB"
        session.model.isAppendedQuery = true
        session.model.detectedLanguage = .english
        session.model.needDetectLanguage = false
        session.model.showAutoLanguage = true
        row.isExpanded = true
        row.result.translatedResults = ["原有译文"]

        var isLoading = false
        var finished = false
        session.onLoading = { loading in
            isLoading = loading
            if !loading { finished = true }
        }

        let blankImage = makeTextImage("")
        session.recognize(blankImage, action: .ocrQuery, autoQuery: true)
        try await waitUntil(iterations: 3000) { finished && !isLoading }

        #expect(session.model.inputText == "A\nB")
        #expect(session.model.ocrImage == nil)
        #expect(session.model.actionType == .shortcutQuery)
        #expect(session.model.isAppendedQuery)
        #expect(session.model.detectedLanguage == .english)
        #expect(!session.model.needDetectLanguage)
        #expect(session.model.showAutoLanguage)
        #expect(row.isExpanded)
        #expect(row.result.translatedText == "原有译文")
    }

    @Test("Appended OCR handles language reset, chained empty interrupt, retry interrupt, and titlebar cancel")
    func appendModeChainedInterruptsAndRetryRollback() async throws {
        let config = AppConfiguration.shared
        let prevAppend = config.enableAppendMode
        let prevOCRService = Defaults[.ocrServiceID]
        let prevYoudaoOCR = Defaults[.enableYoudaoOCR]
        config.enableAppendMode = true
        Defaults[.enableYoudaoOCR] = false
        Defaults[.ocrServiceID] = ServiceType.apple.rawValue
        defer {
            config.enableAppendMode = prevAppend
            Defaults[.enableYoudaoOCR] = prevYoudaoOCR
            Defaults[.ocrServiceID] = prevOCRService
        }

        let session = QuerySession(windowType: .fixed, services: [AppleService()])
        let controller = QueryViewController(session: session)
        session.model.userSourceLanguage = .auto
        session.model.inputText = "Hello"
        session.model.rememberSourceLanguage(.english)
        session.model.detectedLanguage = .english

        var isLoading = false
        var loadingFinishedCount = 0
        let existingLoading = session.onLoading
        session.onLoading = { loading in
            existingLoading?(loading)
            isLoading = loading
            if !loading { loadingFinishedCount += 1 }
        }

        let firstCaptureImage = makeTextImage("Second line")
        let countBeforeFirstCapture = loadingFinishedCount
        session.recognize(firstCaptureImage, action: .ocrQuery, autoQuery: false)
        #expect(session.model.queryFromLanguage == .auto)
        try await waitUntil(iterations: 3000) { loadingFinishedCount > countBeforeFirstCapture && !isLoading }
        let appendedAB = session.model.inputText
        #expect(appendedAB.hasPrefix("Hello\n"))
        #expect(appendedAB.contains("Second"))
        #expect(session.model.ocrImage === firstCaptureImage)

        let englishImage = makeTextImage("Third capture text")
        let blankImage = makeTextImage("")
        let countBeforeChain = loadingFinishedCount
        session.recognize(englishImage, action: .ocrQuery, autoQuery: false)
        session.recognize(blankImage, action: .ocrQuery, autoQuery: false)
        try await waitUntil(iterations: 3000) { loadingFinishedCount > countBeforeChain && !isLoading }
        #expect(session.model.inputText == appendedAB)
        #expect(session.model.ocrImage === firstCaptureImage)

        let countBeforeRetry = loadingFinishedCount
        session.retry(language: .auto)
        session.recognize(blankImage, action: .ocrQuery, autoQuery: false)
        try await waitUntil(iterations: 3000) { loadingFinishedCount > countBeforeRetry && !isLoading }
        #expect(session.model.inputText == appendedAB)
        #expect(session.model.ocrImage === firstCaptureImage)

        session.recognize(englishImage, action: .ocrQuery, autoQuery: false)
        session.model.updateStreamingOCRPreviewText("\(appendedAB)\nPartial preview")
        session.reload([AppleService()], autoQuery: false)
        #expect(session.model.inputText == appendedAB)
        #expect(session.model.ocrImage === firstCaptureImage)
        await settle()
        #expect(session.model.inputText == appendedAB)

        session.recognize(englishImage, action: .ocrQuery, autoQuery: false)
        controller.receiveTitlebarAction(.replaceNewlineWithSpace)
        let editedText = appendedAB.replacingNewlinesWithWhitespace()
        #expect(session.model.inputText == editedText)
        #expect(session.model.ocrImage == nil)
        #expect(session.model.actionType == .inputQuery)
        await settle()
        #expect(session.model.inputText == editedText)
        controller.cancelAutoQuery()
    }

    @Test("Typing before the first appended OCR preview keeps the committed prefix")
    func appendModeTypingBeforeFirstOCRUpdatePreservesPrefix() async throws {
        let config = AppConfiguration.shared
        let prevAppend = config.enableAppendMode
        let prevOCRService = Defaults[.ocrServiceID]
        let prevYoudaoOCR = Defaults[.enableYoudaoOCR]
        config.enableAppendMode = true
        Defaults[.enableYoudaoOCR] = false
        Defaults[.ocrServiceID] = ServiceType.apple.rawValue
        defer {
            config.enableAppendMode = prevAppend
            Defaults[.enableYoudaoOCR] = prevYoudaoOCR
            Defaults[.ocrServiceID] = prevOCRService
        }

        let session = QuerySession(windowType: .fixed, services: [])
        let controller = QueryViewController(session: session)
        let textView = controller.table.input.textView
        session.edit("Hello")
        #expect(textView.string == "Hello")

        session.recognize(makeTextImage("Second line"), action: .ocrQuery, autoQuery: false)
        #expect(textView.string == "Hello")

        let end = NSRange(location: textView.string.utf16.count, length: 0)
        textView.insertText(" world", replacementRange: end)
        #expect(session.model.inputText == "Hello world")
        #expect(session.model.ocrImage == nil)
        #expect(session.model.actionType == .inputQuery)
        await settle()
        #expect(session.model.inputText == "Hello world")
        controller.cancelAutoQuery()
    }

    @Test("Clicking Play during appended OCR does not mutate language or cancel recognition")
    func appendModePlayDuringOCRDoesNotMutateLanguageOrCancelCapture() async throws {
        let config = AppConfiguration.shared
        let prevAppend = config.enableAppendMode
        let prevOCRService = Defaults[.ocrServiceID]
        let prevYoudaoOCR = Defaults[.enableYoudaoOCR]
        config.enableAppendMode = true
        Defaults[.enableYoudaoOCR] = false
        Defaults[.ocrServiceID] = ServiceType.apple.rawValue
        defer {
            config.enableAppendMode = prevAppend
            Defaults[.enableYoudaoOCR] = prevYoudaoOCR
            Defaults[.ocrServiceID] = prevOCRService
        }

        let session = QuerySession(windowType: .none, services: [AppleService()])
        session.model.userSourceLanguage = .auto
        session.model.inputText = "Hello"
        session.model.detectedLanguage = .english

        var isLoading = false
        var finished = false
        session.onLoading = { loading in
            isLoading = loading
            if !loading { finished = true }
        }

        session.recognize(makeTextImage("Second line"), action: .ocrQuery, autoQuery: false)
        var detectCompleted = false
        session.toggleAudio()
        session.detect { detectCompleted = true }
        #expect(session.model.queryFromLanguage == .auto)

        try await waitUntil(iterations: 3000) { finished && !isLoading }
        #expect(!detectCompleted)
        #expect(session.model.inputText.hasPrefix("Hello\n"))
        #expect(session.model.inputText.contains("Second"))
    }

    @Test("Enter, same-text paste, and explicit-language retry rollback stay consistent during appended OCR")
    func appendModeEnterSameTextPasteAndRetryLanguageRollback() async throws {
        let config = AppConfiguration.shared
        let prevAppend = config.enableAppendMode
        let prevOCRService = Defaults[.ocrServiceID]
        let prevYoudaoOCR = Defaults[.enableYoudaoOCR]
        config.enableAppendMode = true
        Defaults[.enableYoudaoOCR] = false
        Defaults[.ocrServiceID] = ServiceType.apple.rawValue
        defer {
            config.enableAppendMode = prevAppend
            Defaults[.enableYoudaoOCR] = prevYoudaoOCR
            Defaults[.ocrServiceID] = prevOCRService
        }

        let session = QuerySession(windowType: .fixed, services: [])
        let controller = QueryViewController(session: session)
        let textView = controller.table.input.textView

        session.edit("Hello")
        let pendingImage = makeTextImage("Second line")
        session.recognize(pendingImage, action: .ocrQuery, autoQuery: false)
        controller.startQueryText(textView.string, actionType: session.model.actionType)
        #expect(session.model.inputText == "Hello")
        #expect(session.model.actionType == .inputQuery)
        #expect(session.model.ocrImage == nil)
        await settle()
        #expect(session.model.inputText == "Hello")

        session.recognize(pendingImage, action: .ocrQuery, autoQuery: false)
        textView.insertText("Hello", replacementRange: NSRange(location: 0, length: textView.string.utf16.count))
        #expect(session.model.actionType == .inputQuery)
        #expect(session.model.ocrImage == nil)
        #expect(session.committedInputText == "Hello")
        await settle()
        #expect(session.model.inputText == "Hello")

        var isLoading = false
        var loadingFinishedCount = 0
        let existingLoading = session.onLoading
        session.onLoading = { loading in
            existingLoading?(loading)
            isLoading = loading
            if !loading { loadingFinishedCount += 1 }
        }
        let countBeforeAppend = loadingFinishedCount
        session.recognize(pendingImage, action: .ocrQuery, autoQuery: false)
        try await waitUntil(iterations: 3000) { loadingFinishedCount > countBeforeAppend && !isLoading }
        let appendedAB = session.model.inputText
        #expect(appendedAB.hasPrefix("Hello\n"))
        session.model.ocrImage = nil
        session.model.rememberSourceLanguage(.french)
        session.model.ocrImage = pendingImage
        session.model.detectedLanguage = .english
        session.model.needDetectLanguage = false
        session.model.showAutoLanguage = true

        let blankImage = makeTextImage("")
        let countBeforeRetry = loadingFinishedCount
        session.retry(language: .japanese)
        #expect(textView.string == appendedAB)
        #expect(session.model.queryFromLanguage == .japanese)
        session.recognize(blankImage, action: .ocrQuery, autoQuery: false)
        try await waitUntil(iterations: 3000) { loadingFinishedCount > countBeforeRetry && !isLoading }
        #expect(session.model.inputText == appendedAB)
        #expect(session.model.ocrImage === pendingImage)
        #expect(session.model.detectedLanguage == .english)
        #expect(!session.model.needDetectLanguage)
        #expect(session.model.showAutoLanguage)
        controller.cancelAutoQuery()
    }

    @Test("Disabling append mode preserves the current OCR aggregate on retry or language change")
    func disablingAppendModePreservesExistingOCRAggregateOnRetryAndLanguageChange() async throws {
        let config = AppConfiguration.shared
        let prevAppend = config.enableAppendMode
        let prevOCRService = Defaults[.ocrServiceID]
        let prevYoudaoOCR = Defaults[.enableYoudaoOCR]
        config.enableAppendMode = true
        Defaults[.enableYoudaoOCR] = false
        Defaults[.ocrServiceID] = ServiceType.apple.rawValue
        defer {
            config.enableAppendMode = prevAppend
            Defaults[.enableYoudaoOCR] = prevYoudaoOCR
            Defaults[.ocrServiceID] = prevOCRService
        }

        let session = QuerySession(windowType: .fixed, services: [])
        let controller = QueryViewController(session: session)
        let textView = controller.table.input.textView
        session.model.userSourceLanguage = .auto

        var isLoading = false
        var loadingFinishedCount = 0
        let existingLoading = session.onLoading
        session.onLoading = { loading in
            existingLoading?(loading)
            isLoading = loading
            if !loading { loadingFinishedCount += 1 }
        }

        let firstImage = makeTextImage("First line")
        let countBeforeFirst = loadingFinishedCount
        session.recognize(firstImage, action: .ocrQuery, autoQuery: false)
        try await waitUntil(iterations: 3000) { loadingFinishedCount > countBeforeFirst && !isLoading }
        let firstText = session.model.inputText
        #expect(firstText.contains("First"))
        #expect(session.model.ocrImage === firstImage)

        let secondImage = makeTextImage("Second line")
        let countBeforeSecond = loadingFinishedCount
        session.recognize(secondImage, action: .ocrQuery, autoQuery: false)
        try await waitUntil(iterations: 3000) { loadingFinishedCount > countBeforeSecond && !isLoading }
        let appendedAB = session.model.inputText
        #expect(appendedAB.hasPrefix("\(firstText)\n"))
        #expect(appendedAB.contains("Second"))
        #expect(session.model.ocrImage === secondImage)

        config.enableAppendMode = false

        let countBeforeRetry = loadingFinishedCount
        session.retry(language: .auto)
        #expect(textView.string == appendedAB)
        try await waitUntil(iterations: 3000) { loadingFinishedCount > countBeforeRetry && !isLoading }
        #expect(session.model.inputText.hasPrefix("\(firstText)\n"))
        #expect(session.model.inputText.contains("Second"))
        #expect(session.model.ocrImage === secondImage)

        let countBeforeLanguageChange = loadingFinishedCount
        session.model.userTargetLanguage = .japanese
        session.retry(language: .auto)
        #expect(textView.string == appendedAB)
        try await waitUntil(iterations: 3000) { loadingFinishedCount > countBeforeLanguageChange && !isLoading }
        #expect(session.model.inputText.hasPrefix("\(firstText)\n"))
        #expect(session.model.inputText.contains("Second"))
        #expect(session.model.ocrImage === secondImage)

        session.retry(language: .english)
        session.reload([], autoQuery: false)
        #expect(session.model.inputText == appendedAB)
        #expect(session.model.ocrImage === secondImage)

        let freshImage = makeTextImage("Fresh capture")
        let countBeforeFresh = loadingFinishedCount
        session.recognize(freshImage, action: .ocrQuery, autoQuery: false)
        try await waitUntil(iterations: 3000) { loadingFinishedCount > countBeforeFresh && !isLoading }
        #expect(!session.model.inputText.hasPrefix("\(firstText)\n"))
        #expect(session.model.inputText.contains("Fresh"))
        #expect(session.model.ocrImage === freshImage)
        controller.cancelAutoQuery()
    }

    @Test("Explicit OCR retry language survives append merge while auto retry still detects the aggregate")
    func explicitOCRRetryLanguageSurvivesAppendMerge() async throws {
        let config = AppConfiguration.shared
        let prevAppend = config.enableAppendMode
        let prevOCRService = Defaults[.ocrServiceID]
        let prevYoudaoOCR = Defaults[.enableYoudaoOCR]
        let prevRecords = config.enableQueryRecords
        config.enableAppendMode = true
        config.enableQueryRecords = false
        Defaults[.enableYoudaoOCR] = false
        Defaults[.ocrServiceID] = ServiceType.apple.rawValue
        defer {
            config.enableAppendMode = prevAppend
            config.enableQueryRecords = prevRecords
            Defaults[.enableYoudaoOCR] = prevYoudaoOCR
            Defaults[.ocrServiceID] = prevOCRService
        }

        let translator = RecordingTranslationService()
        let session = QuerySession(windowType: .fixed, services: [translator])
        let controller = QueryViewController(session: session)
        session.model.userSourceLanguage = .auto
        session.model.userTargetLanguage = .japanese

        let chinesePrefix = "这是一段用于测试混合语言检测的中文前文"
        session.edit(chinesePrefix)

        let englishImage = makeTextImage("Second line")
        session.recognize(englishImage, action: .ocrQuery, autoQuery: true)
        try await waitUntil(iterations: 3000) { translator.recordedRequests.count == 1 }
        let appendedText = session.model.inputText
        #expect(appendedText.hasPrefix("\(chinesePrefix)\n"))
        #expect(appendedText.contains("Second"))
        #expect(session.model.detectedLanguage == .simplifiedChinese)
        #expect(translator.recordedRequests[0].from == .simplifiedChinese)

        session.retry(language: .english)
        try await waitUntil(iterations: 3000) { translator.recordedRequests.count == 2 }
        #expect(session.model.inputText == appendedText)
        #expect(session.model.detectedLanguage == .english)
        #expect(!session.model.needDetectLanguage)
        #expect(session.model.showAutoLanguage)
        #expect(translator.recordedRequests[1].text == appendedText)
        #expect(translator.recordedRequests[1].from == .english)

        session.retry(language: .auto)
        try await waitUntil(iterations: 3000) { translator.recordedRequests.count == 3 }
        #expect(session.model.inputText == appendedText)
        #expect(session.model.detectedLanguage == .simplifiedChinese)
        #expect(translator.recordedRequests[2].from == .simplifiedChinese)
        controller.cancelAutoQuery()
    }

    @Test("Preserving selection rows on OCR append disables and refreshes Replace without clearing translations")
    func preservingRowsOnOCRAppendDisablesAndRefreshesReplace() async throws {
        let config = AppConfiguration.shared
        let prevAppend = config.enableAppendMode
        let prevOCRService = Defaults[.ocrServiceID]
        let prevYoudaoOCR = Defaults[.enableYoudaoOCR]
        let monitor = EventMonitor.shared
        let prevEditable = monitor.isSelectedTextEditable
        config.enableAppendMode = true
        Defaults[.enableYoudaoOCR] = false
        Defaults[.ocrServiceID] = ServiceType.apple.rawValue
        monitor.isSelectedTextEditable = true
        defer {
            config.enableAppendMode = prevAppend
            Defaults[.enableYoudaoOCR] = prevYoudaoOCR
            Defaults[.ocrServiceID] = prevOCRService
            monitor.isSelectedTextEditable = prevEditable
        }

        let session = QuerySession(windowType: .none, services: [AppleService()])
        let row = try #require(session.results.rows.first)
        session.model.actionType = .shortcutQuery
        session.model.isAppendedQuery = false
        session.model.inputText = "A"
        session.results.reset()
        #expect(row.showReplacement)
        row.isExpanded = true
        row.result.translatedResults = ["A的译文"]

        var refreshedRows: [ResultRowState] = []
        session.results.onRefresh = { refreshed, _ in
            refreshedRows.append(refreshed)
        }
        var isLoading = false
        var finished = false
        session.onLoading = { loading in
            isLoading = loading
            if !loading { finished = true }
        }

        session.recognize(makeTextImage(""), action: .ocrQuery, autoQuery: true)
        #expect(!row.showReplacement)
        #expect(refreshedRows.contains { $0 === row })
        #expect(row.isExpanded)
        #expect(row.result.translatedText == "A的译文")

        try await waitUntil(iterations: 3000) { finished && !isLoading }
        #expect(session.model.inputText == "A")
        #expect(session.model.actionType == .shortcutQuery)
        #expect(!session.model.isAppendedQuery)
        #expect(row.isExpanded)
        #expect(row.result.translatedText == "A的译文")
        #expect(!row.showReplacement)
    }
}

private func makeTextImage(_ text: String) -> NSImage {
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

private func waitUntil(iterations: Int = 600, _ condition: () -> Bool) async throws {
    // Count opportunities to run the main-actor callback. Other suites can hold the
    // main thread for several seconds while restoring persisted service settings.
    for _ in 0 ..< iterations {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    try #require(condition())
}

private func settle() async { try? await Task.sleep(for: .milliseconds(100)) }

// MARK: - ControlledOCRService

private final class ControlledOCRService: QueryService {
    // MARK: Internal

    var started: Bool { lock.withLock { callback != nil } }

    override func ocr(
        _: NSImage,
        from _: TranslationLanguage,
        to _: TranslationLanguage,
        onDelta: @escaping @Sendable (String) -> ()
    ) async throws
        -> OCRResult? {
        try await withCheckedThrowingContinuation { continuation in
            lock.withLock { self.callback = onDelta; self.continuation = continuation }
        }
    }

    func emit(_ delta: String) { lock.withLock { callback }?(delta) }
    func finish(_ text: String) {
        let result = OCRResult(); result.mergedText = text; result.from = .english
        takeContinuation()?.resume(returning: result)
    }

    func fail() { takeContinuation()?.resume(throwing: CocoaError(.fileReadUnknown)) }

    // MARK: Private

    private let lock = NSLock()
    private var callback: (@Sendable (String) -> ())?
    private var continuation: CheckedContinuation<OCRResult?, Error>?

    private func takeContinuation() -> CheckedContinuation<OCRResult?, Error>? {
        lock.withLock { defer { continuation = nil }; return continuation }
    }
}

// MARK: - SingleResultOCRService

private final class SingleResultOCRService: QueryService {
    override func serviceType() -> ServiceType { .apple }
    override func ocr(_: NSImage, from _: TranslationLanguage, to _: TranslationLanguage) async throws -> OCRResult? {
        let result = OCRResult(); result.mergedText = "ordinary OCR"; result.from = .english; return result
    }
}

// MARK: - RecordingTranslationService

private final class RecordingTranslationService: QueryService {
    // MARK: Internal

    override var enabledAutoQuery: Bool {
        get { true }
        set {}
    }

    var recordedRequests: [(text: String, from: TranslationLanguage)] {
        lock.withLock { requests }
    }

    override func serviceType() -> ServiceType { .apple }
    override func name() -> String { "Recording" }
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
}
