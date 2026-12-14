//
//  ActionManager.swift
//  Easydict
//
//  Created by tisfeng on 2025/8/29.
//  Copyright © 2025 izual. All rights reserved.
//

import AppKit
import Defaults
import Foundation
import SelectedTextKit

// MARK: - ActionManager

/// Singleton class responsible for handling various application actions
@objc(EZActionManager)
class ActionManager: NSObject {
    // MARK: Internal

    // MARK: - Singleton

    @objc static let shared = ActionManager()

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
        let sourceLanguage = request.sourceLanguage.map(Language.language(fromCode:)) ?? .auto
        let targetLanguage = Language.language(fromCode: request.targetLanguage)
        queryModel.detectedLanguage = sourceLanguage
        queryModel.userSourceLanguage = sourceLanguage
        queryModel.userTargetLanguage = targetLanguage
    }

    /// Returns finalized non-streaming replacement text after applying provider script postprocessing.
    static func replacementText(
        from result: QueryResult,
        service: QueryService,
        targetLanguage: Language
    )
        -> String? {
        if service.autoConvertTraditionalChinese(), targetLanguage == .traditionalChinese {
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
        from sourceLanguage: Language,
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
            [EZWindowType.main, .fixed, .mini].flatMap { LocalStorage.shared().allServiceTypes($0) }
    }

    // MARK: - Core Action Methods

    /// Common method to execute text replacement actions
    private func executeTextReplacementAction(_ type: ProcessingType) async {
        let enableSelectAll = Defaults[.autoSelectAllTextFieldText]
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

        // Prepare translation request
        guard let prepared = await prepareTranslationRequest(queryText: queryText, type: type) else {
            return
        }

        // Execute the selected service.
        await performTranslationService(
            request: prepared.request,
            queryModel: prepared.queryModel,
            elementInfo: elementInfo,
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
        guard let queryModel = try? await DetectManager().detectText(queryText) else {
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
        elementInfo: FocusedElementInfo,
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
            let sourceLanguage = request.sourceLanguage.map(Language.language(fromCode:)) ?? .auto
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
            let contentStream: AsyncThrowingStream<String, Error>
            if let streamService = service as? StreamService {
                if let ollamaService = streamService as? OllamaService,
                   ollamaService.validModels.allSatisfy(\.isEmpty),
                   Defaults[ollamaService.modelKey].isEmpty {
                    await ollamaService.ensureLocalModelsLoaded()
                }
                logInfo("Using model: \(streamService.model)")
                let rawStream = try await streamService.contentStreamTranslate(request: request)
                contentStream = type == .translate && Self.shouldHideThinkTagContent(for: streamService)
                    ? Self.filteringThinkTagContent(from: rawStream)
                    : rawStream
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
                let targetLanguage = Language.language(fromCode: request.targetLanguage)
                guard let text = Self.replacementText(
                    from: result,
                    service: service,
                    targetLanguage: targetLanguage
                )
                else { throw QueryError(type: .noResult) }
                contentStream = AsyncThrowingStream { continuation in
                    continuation.yield(text)
                    continuation.finish()
                }
            }
            try Task.checkCancellation()
            try await replaceTextWithStream(
                contentStream, elementInfo: elementInfo, rejectWhitespaceOnly: type == .translate
            )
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

    /// Replace text with streaming data
    @MainActor
    private func replaceTextWithStream(
        _ contentStream: AsyncThrowingStream<String, Error>,
        elementInfo: FocusedElementInfo,
        rejectWhitespaceOnly: Bool
    ) async throws {
        logInfo("Replacing text with streaming content")

        // For avoding polluting user pasteboard content, we need to save and restore it when AX is not supported.
        let pasteboard = NSPasteboard.general
        var snapshotItems: [NSPasteboardItem]?

        let isSupportedAX = elementInfo.isSupportedAXElement
        if !isSupportedAX {
            snapshotItems = pasteboard.backupItems()
        }

        defer {
            if let snapshotItems, !isSupportedAX {
                pasteboard.restoreItems(snapshotItems)
            }
        }

        do {
            let textStrategy = systemUtility.textStrategies(for: elementInfo)

            /**
             - Note:
             For GitHub web text area, if select all and insert empty string,
             it will clear the text area and lose focus.
             So we do not insert empty string.
             */

            var result = ""
            var pendingText = ""
            var hasInsertedContent = false
            var insertTask: Task<(), Never>?

            func flushPendingIfNeeded() {
                guard insertTask == nil, !pendingText.isEmpty else { return }
                let chunk = pendingText
                pendingText = ""
                insertTask = Task { @MainActor in
                    await systemUtility.insertText(chunk, using: textStrategy)
                    insertTask = nil
                    flushPendingIfNeeded()
                }
            }

            do {
                for try await content in contentStream where !content.isEmpty {
                    result += content
                    pendingText += content
                    if rejectWhitespaceOnly, !hasInsertedContent {
                        // Preserve leading whitespace, but do not replace the selection until text arrives.
                        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                    }
                    hasInsertedContent = true
                    flushPendingIfNeeded()
                }
                while let running = insertTask {
                    await running.value
                }
            } catch {
                if error is CancellationError || Task.isCancelled || (rejectWhitespaceOnly && !hasInsertedContent) {
                    pendingText = ""
                } else {
                    flushPendingIfNeeded()
                }
                while let running = insertTask {
                    await running.value
                }
                throw error
            }
            guard !result.isEmpty,
                  !rejectWhitespaceOnly || hasInsertedContent else { throw QueryError(type: .noResult) }
            logInfo("Final replacement result: \(result.prettyJSONString)")
        } catch {
            logError("Streaming replacement failed: \(error)")
            throw error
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
