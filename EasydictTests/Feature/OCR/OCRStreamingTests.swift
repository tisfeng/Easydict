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

    private func waitUntil(_ condition: () -> Bool) async throws {
        // Count opportunities to run the main-actor callback. Other suites can hold the
        // main thread for several seconds while restoring persisted service settings.
        for _ in 0 ..< 600 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition())
    }

    private func settle() async { try? await Task.sleep(for: .milliseconds(100)) }
}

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
