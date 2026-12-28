//
//  ActionManager.swift
//  Easydict
//
//  Created by tisfeng on 2025/8/29.
//  Copyright © 2025 izual. All rights reserved.
//

import AppKit
import AXSwift
import Defaults
import Foundation
import SelectedTextKit

// MARK: - ActionManager

/// Singleton class responsible for handling various application actions
class ActionManager {
    // MARK: Internal

    // MARK: - Singleton

    static let shared = ActionManager()

    var polishService = PolishingService()

    /// Reuses capability-check instances while reading their current service configuration.
    @MainActor
    var translateAndReplaceServiceIDs: [String] {
        let identifiers = configuredTranslationReplacementServiceIDs
        translationReplacementCandidates = translationReplacementCandidates.filter { identifiers.contains($0.key) }
        var seen = Set<String>()
        return identifiers.filter { identifier in
            guard seen.insert(identifier).inserted else { return false }
            let service = translationReplacementCandidates[identifier] ??
                QueryServiceFactory.shared.service(withTypeId: identifier)
            translationReplacementCandidates[identifier] = service
            guard let service, !(service is AIToolService) else { return false }
            return service.supportedQueryType().contains(.translation)
        }
    }

    /// Aligns `queryModel`'s effective source and target languages with the languages frozen in `request`.
    /// Running on `MainActor` drains any queued initial `Defaults` observation callbacks first.
    @MainActor
    static func alignQueryModel(_ queryModel: QueryModel, with request: TranslationRequest) {
        let sourceLanguage = request.sourceLanguage.map(TranslationLanguage.language(fromCode:)) ?? .auto
        let targetLanguage = TranslationLanguage.language(fromCode: request.targetLanguage)
        queryModel.detectedLanguage = sourceLanguage
        queryModel.userSourceLanguage = sourceLanguage
        queryModel.userTargetLanguage = targetLanguage
    }

    /// Returns finalized non-streaming replacement text after applying provider script postprocessing.
    static func replacementText(
        from result: QueryResult,
        service: QueryService,
        targetLanguage: TranslationLanguage
    )
        -> String? {
        if service.autoConvertTraditionalChinese(for: result), targetLanguage == .traditionalChinese {
            result.convertToTraditionalChineseResult()
        }
        guard let text = result.translatedText,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return nil
        }
        return text
    }

    /// Returns whether `streamService` hides `<think>...</think>` blocks according to its instance preference.
    static func shouldHideThinkTagContent(for streamService: StreamService) -> Bool {
        Defaults[streamService.thinkTagKey]
    }

    /// Strips a leading `<think>...</think>` block across arbitrary stream chunk boundaries.
    static func filteringThinkTagContent(
        from stream: AsyncThrowingStream<String, Error>
    )
        -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var filter = ThinkTagStreamFilter()
                do {
                    for try await chunk in stream {
                        let filtered = filter.process(chunk)
                        if !filtered.isEmpty {
                            continuation.yield(filtered)
                        }
                    }
                    let trailing = filter.finish()
                    if !trailing.isEmpty {
                        continuation.yield(trailing)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    /// Returns whether `service` can perform Translate and Replace for `text` without truncating it.
    func canPerformTranslationReplacement(
        for text: String,
        from sourceLanguage: TranslationLanguage,
        using service: QueryService
    )
        -> Bool {
        !(service is AIToolService)
            && service.supportedQueryType().contains(.translation)
            && !service.truncatesTranslationInput(text, from: sourceLanguage)
    }

    // MARK: - Text Field Detection and Access

    // MARK: - Public Methods

    /// Translate selected text and replace it with the translation result
    func translateAndReplace() async {
        logInfo("Translate and Replace")
        await executeTextReplacementAction(.translate)
    }

    /// Polish selected text and replace it with the polished result
    func polishAndReplace() async {
        logInfo("Polish and Replace")
        await executeTextReplacementAction(.polish)
    }

    // MARK: Private

    /// Type of text processing action
    private enum ProcessingType {
        case translate
        case polish
    }

    private let systemUtility = SystemUtility.shared

    @MainActor private var translationReplacementCandidates: [String: QueryService] = [:]

    private var configuredTranslationReplacementServiceIDs: [String] {
        [ServiceType.builtInAI.rawValue] +
            [QueryWindowType.main, .fixed, .mini].flatMap { ServiceStore.shared.allServiceTypes($0) }
    }

    // MARK: - Core Action Methods

    /// Common method to execute text replacement actions
    private func executeTextReplacementAction(_ type: ProcessingType) async {
        let enableSelectAll = Defaults[.autoSelectAllTextFieldText]
        let original = ReplacementTarget.capture()
        let elementInfo = await systemUtility.focusedElementInfo(enableSelectAll: enableSelectAll)

        // Prepare translation request
        var queryText = elementInfo.focusedText
        if queryText?.isEmpty ?? true {
            queryText = await systemUtility.getSelectedText()
        }

        guard let queryText, !queryText.isEmpty else {
            logInfo("No text selected or focused for \(type), skipping action")
            return
        }

        let target = original?.confirmed(for: queryText, allowSelectAll: enableSelectAll)
        guard let prepared = await prepareTranslationRequest(queryText: queryText, type: type) else {
            return
        }

        // Execute the selected service.
        await performTranslationService(
            request: prepared.request,
            queryModel: prepared.queryModel,
            target: target,
            type: type
        )
    }

    // MARK: - Helper Methods

    /// Prepare translation request from text field information
    /// - Parameters:
    ///   - queryText: Selected or focused text to translate or polish.
    ///   - type: The type of processing (translate or polish)
    /// - Returns: A configured TranslationRequest or nil if preparation fails
    private func prepareTranslationRequest(
        queryText: String,
        type: ProcessingType
    ) async
        -> (request: TranslationRequest, queryModel: QueryModel)? {
        // Detect language and target
        guard let queryModel = try? await LanguageDetector().detectText(queryText) else {
            logError("Failed to detect target language, skipping \(type) and replace")
            return nil
        }
        queryModel.inputText = queryText
        let detectedLanguage = queryModel.detectedLanguage
        let targetLanguage = queryModel.queryTargetLanguage

        // Create base request
        var request = TranslationRequest(
            text: queryText,
            sourceLanguage: detectedLanguage.code,
            targetLanguage: targetLanguage.code,
            serviceType: "",
            queryType: .translation
        )

        // Set service type based on processing type
        switch type {
        case .translate:
            let identifier = Defaults[.translateAndReplaceServiceID]
            guard configuredTranslationReplacementServiceIDs.contains(identifier) else {
                await showTranslationReplacementFailure()
                return nil
            }
            request.serviceType = identifier
        case .polish:
            request.serviceType = polishService.serviceType().rawValue
        }

        return (request, queryModel)
    }

    // MARK: - Streaming Service Methods

    /// Reuses the same insertion path for streaming and complete translation results.
    private func performTranslationService(
        request: TranslationRequest,
        queryModel: QueryModel,
        target: ReplacementTarget?,
        type: ProcessingType
    ) async {
        guard let service = QueryServiceFactory.shared.service(withTypeId: request.serviceType)
        else {
            logError("Service type \(request.serviceType) not found")
            if type == .translate {
                await showTranslationReplacementFailure()
            }
            return
        }

        if type == .translate {
            let sourceLanguage = request.sourceLanguage.map(TranslationLanguage.language(fromCode:)) ?? .auto
            guard canPerformTranslationReplacement(for: request.text, from: sourceLanguage, using: service) else {
                logInfo(
                    "Skipping translate and replace for \(service.serviceType().rawValue): unsupported or exceeds input limit"
                )
                await showTranslationReplacementFailure()
                return
            }
        }

        await Self.alignQueryModel(queryModel, with: request)
        service.queryModel = queryModel
        defer { _ = service }

        do {
            try Task.checkCancellation()
            let output: String
            if let streamService = service as? StreamService {
                if let ollamaService = streamService as? OllamaService,
                   ollamaService.validModels.allSatisfy(\.isEmpty),
                   Defaults[ollamaService.modelKey].isEmpty {
                    await ollamaService.ensureLocalModelsLoaded()
                }
                logInfo("Using model: \(streamService.model)")
                let rawStream = try await streamService.contentStreamTranslate(request: request)
                let contentStream = type == .translate && Self.shouldHideThinkTagContent(for: streamService)
                    ? Self.filteringThinkTagContent(from: rawStream)
                    : rawStream
                // A later chunk must never follow focus to another selection.
                output = try await contentStream.reduce(into: "") { $0 += $1 }
            } else {
                let result: QueryResult
                do {
                    result = try await service.translate(request: request)
                } catch {
                    if let appleService = service as? AppleService {
                        await appleService.teardownTranslationService()
                    }
                    throw error
                }
                if let appleService = service as? AppleService {
                    await appleService.teardownTranslationService()
                }
                if let error = result.error { throw error }
                let targetLanguage = TranslationLanguage.language(fromCode: request.targetLanguage)
                guard let text = Self.replacementText(
                    from: result,
                    service: service,
                    targetLanguage: targetLanguage
                )
                else { throw QueryError(type: .noResult) }
                output = text
            }
            guard !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw QueryError(type: .noResult)
            }
            await MainActor.run {
                guard !Task.isCancelled else { return }
                if target?.replace(with: output) != true {
                    ReplacementResultPanel.present(output)
                }
            }
        } catch {
            if Task.isCancelled {
                logInfo("Streaming task cancelled")
            } else {
                logError("stream failed: \(error.localizedDescription)")
                if type == .translate {
                    await showTranslationReplacementFailure()
                }
            }
        }
    }

    @MainActor
    private func showTranslationReplacementFailure() {
        AppToast.banner(
            NSLocalizedString("text_replacement.translation.failed", comment: ""),
            kind: .error
        )
    }
}

// MARK: - ThinkTagStreamFilter

private struct ThinkTagStreamFilter {
    // MARK: Internal

    mutating func process(_ chunk: String) -> String {
        guard !chunk.isEmpty else { return "" }

        switch state {
        case .detectingPrefix:
            buffer += chunk
            let trimmed = buffer.drop(while: \.isWhitespace)
            guard !trimmed.isEmpty else { return "" }

            if trimmed.hasPrefix(Self.startTag) {
                buffer = String(trimmed.dropFirst(Self.startTag.count))
                state = .insideThinkTag
                return consumeInsideThinkTag()
            }

            if Self.startTag.hasPrefix(trimmed) {
                return ""
            }

            let flushed = buffer
            buffer = ""
            state = .passthrough
            return flushed

        case .insideThinkTag:
            buffer += chunk
            return consumeInsideThinkTag()

        case .trimmingAfterThinkTag:
            let trimmed = chunk.drop(while: \.isWhitespace)
            guard !trimmed.isEmpty else { return "" }
            state = .passthrough
            return String(trimmed)

        case .passthrough:
            return chunk
        }
    }

    mutating func finish() -> String {
        switch state {
        case .detectingPrefix:
            let flushed = buffer
            buffer = ""
            state = .passthrough
            return flushed
        case .insideThinkTag, .passthrough, .trimmingAfterThinkTag:
            buffer = ""
            return ""
        }
    }

    // MARK: Private

    private enum State {
        case detectingPrefix
        case insideThinkTag
        case trimmingAfterThinkTag
        case passthrough
    }

    private static let startTag = "<think>"
    private static let endTag = "</think>"

    private var state: State = .detectingPrefix
    private var buffer = ""

    private mutating func consumeInsideThinkTag() -> String {
        if let endRange = buffer.range(of: Self.endTag) {
            let remainder = String(buffer[endRange.upperBound...])
            buffer = ""
            let trimmed = remainder.drop(while: \.isWhitespace)
            if trimmed.isEmpty {
                state = .trimmingAfterThinkTag
                return ""
            }
            state = .passthrough
            return String(trimmed)
        }

        // Retain only the tail that could form a split closing tag across chunks.
        let keepCount = Self.endTag.count - 1
        if buffer.count > keepCount {
            buffer = String(buffer.suffix(keepCount))
        }
        return ""
    }
}

// MARK: - ReplacementTarget

/// Snapshot the actual AX selection before any asynchronous work, including text retrieval.
private struct ReplacementTarget {
    // MARK: Internal

    let element: UIElement
    let pid: pid_t
    let range: CFRange
    let text: String

    static func capture() -> Self? {
        guard let element = try? SystemUtility.shared.focusedTextFieldElement(),
              let pid = try? element.pid(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let range = try? element.selectedTextRange(),
              range.location >= 0, range.length >= 0,
              let text = range.length > 0 ? try? element.selectedText() : try? element.value(),
              !text.isEmpty else { return nil }
        return Self(element: element, pid: pid, range: range, text: text)
    }

    /// Auto-select may turn an empty range into a selection of the original entire field.
    func confirmed(for input: String, allowSelectAll: Bool) -> Self? {
        guard text.utf16.elementsEqual(input.utf16),
              let current = Self.capture(), matches(current, allowSelectAll: allowSelectAll)
        else { return nil }
        return current
    }

    func replace(with output: String) -> Bool {
        guard (try? element.attributeIsSettable(.selectedText)) == true,
              let current = Self.capture(), matches(current, allowSelectAll: false)
        else { return false }
        do {
            // Write to the captured control, never to a new focus or a simulated paste.
            try element.setAttribute(.selectedText, value: output)
            return true
        } catch {
            return false
        }
    }

    // MARK: Private

    private func matches(_ current: Self, allowSelectAll: Bool) -> Bool {
        guard pid == current.pid, CFEqual(element.element, current.element.element),
              current.range.length > 0, current.range.length == text.utf16.count,
              current.text.utf16.elementsEqual(text.utf16) else { return false }
        if allowSelectAll, range.length == 0 {
            return current.range.location == 0
        }
        return range.location == current.range.location && range.length == current.range.length
    }
}

// MARK: - ReplacementResultPanel

/// Keep each uninserted result selectable until the user closes it, without taking focus.
private final class ReplacementResultPanel: NSPanel {
    // MARK: Internal

    override func close() {
        super.close()
        Self.openPanels.remove(self)
    }

    static func present(_ output: String) {
        let panel = ReplacementResultPanel(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 220),
            styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.title = NSLocalizedString("text_replacement.not_inserted", comment: "")
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return }
        view.isEditable = false
        view.isSelectable = true
        view.font = .systemFont(ofSize: NSFont.systemFontSize)
        view.textContainerInset = NSSize(width: 12, height: 12)
        view.string = output
        panel.contentView = scroll
        panel.center()
        openPanels.insert(panel)
        panel.orderFrontRegardless()
    }

    // MARK: Private

    private static var openPanels = Set<ReplacementResultPanel>()
}
