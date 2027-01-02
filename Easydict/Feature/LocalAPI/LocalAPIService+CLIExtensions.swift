//
//  LocalAPIService+CLIExtensions.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/26.
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
import Foundation

extension LocalAPIService {
    // MARK: - Languages

    func listLanguages() -> [CLILanguageInfo] {
        let englishLocale = Locale(identifier: "en")
        return TranslationLanguage.allCases
            .filter { $0 != .auto }
            .map { language in
                CLILanguageInfo(
                    code: language.code,
                    id: language.rawValue,
                    name: language.localizedName,
                    englishName: language.localizedName(in: englishLocale)
                )
            }
    }

    // MARK: - Batch Translation

    /// Runs translation concurrently across multiple services and returns results in requested order.
    func translateBatchForCLI(payload: CLITranslatePayload) async throws -> [CLITranslateItem] {
        let targetWindow = mapWindowType(payload.window ?? .fixed)
        let rawIDs = payload.allEnabledServices
            ? ServiceStore.shared.enabledServiceTypeIDs(targetWindow)
            : payload.serviceTypes.map { resolveServiceTypeID($0, window: payload.window) }

        var seen = Set<String>()
        let serviceIDs = rawIDs.filter { seen.insert($0).inserted }
        guard !serviceIDs.isEmpty else {
            throw LocalAPIError(code: .invalidInput, message: "No translation services specified")
        }

        let (resolvedFrom, resolvedTo) = try await resolveLanguages(
            text: payload.text,
            sourceLanguage: payload.sourceLanguage,
            targetLanguage: payload.targetLanguage
        )

        let orderedResults = await withTaskGroup(of: (Int, CLITranslateItem).self) { group in
            for (index, serviceID) in serviceIDs.enumerated() {
                group.addTask {
                    guard let service = QueryServiceFactory.shared.service(withTypeId: serviceID) else {
                        return (
                            index,
                            CLITranslateItem(
                                serviceType: serviceID,
                                serviceName: serviceID,
                                translatedText: nil,
                                sourceLanguage: resolvedFrom.code,
                                targetLanguage: resolvedTo.code,
                                htmlStrings: nil,
                                dictionaryEntry: nil,
                                error: "Unsupported service type: \(serviceID)"
                            )
                        )
                    }

                    if let appleDictionary = service as? AppleDictionaryService,
                       let names = payload.appleDictionaryNames {
                        appleDictionary.appleDictionaryNames = names
                    }

                    let request = TranslationRequest(
                        text: payload.text,
                        sourceLanguage: resolvedFrom.code,
                        targetLanguage: resolvedTo.code,
                        serviceType: serviceID,
                        appleDictionaryNames: payload.appleDictionaryNames,
                        queryType: self.queryTextType(from: payload.queryMode)
                    )

                    do {
                        try self.rejectUnauthorizedCLIPluginService(service)
                        let (output, _) = try await self.executeTranslation(
                            service: service,
                            request: request,
                            stream: false,
                            recordVocabulary: payload.recordVocabulary,
                            invocationSource: .cli,
                            onChunk: { _ in }
                        )
                        return (
                            index,
                            CLITranslateItem(
                                serviceType: output.serviceType,
                                serviceName: service.name(),
                                translatedText: output.translatedText,
                                sourceLanguage: output.sourceLanguage.code,
                                targetLanguage: output.targetLanguage.code,
                                htmlStrings: output.htmlStrings,
                                dictionaryEntry: self.encodeJSONValue(output.dictionaryEntry),
                                error: nil
                            )
                        )
                    } catch {
                        let queryError = QueryError.queryError(from: error)
                        let message = queryError?.localizedDescription ?? error.localizedDescription
                        return (
                            index,
                            CLITranslateItem(
                                serviceType: serviceID,
                                serviceName: service.name(),
                                translatedText: nil,
                                sourceLanguage: resolvedFrom.code,
                                targetLanguage: resolvedTo.code,
                                htmlStrings: nil,
                                dictionaryEntry: nil,
                                error: message
                            )
                        )
                    }
                }
            }

            var ordered = [(Int, CLITranslateItem)]()
            ordered.reserveCapacity(serviceIDs.count)
            for await entry in group {
                ordered.append(entry)
            }
            return ordered.sorted { $0.0 < $1.0 }.map(\.1)
        }
        try Task.checkCancellation()
        return orderedResults
    }

    // MARK: - AI Tools (Polish, Summary, Explain)

    func resolveAIToolService(command: CLICommand, requested: String?) throws -> StreamService {
        let tool: AIToolService
        switch command {
        case .polish:
            tool = PolishingService()
        case .summary:
            tool = SummaryService()
        case .explain:
            tool = ExplainService()
        default:
            throw LocalAPIError(code: .invalidRequest, message: "Expected an AI tool command")
        }

        guard let name = requested?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
            return tool
        }
        // Translation-only providers and other tools bypass the shared chat prompt builder.
        guard let id = canonicalServiceTypeID(name),
              let provider = QueryServiceFactory.shared.service(withTypeId: id) as? StreamService,
              !(provider is DoubaoService)
        else {
            throw LocalAPIError(code: .unsupportedService, message: "Unsupported \(command.rawValue) service: \(name)")
        }
        if provider.serviceType() == tool.serviceType() { return provider }
        guard !(provider is AIToolService) else {
            throw LocalAPIError(code: .unsupportedService, message: "Cannot use \(name) for \(command.rawValue)")
        }
        provider.overrideChatMessageBuilder = tool.chatMessageDicts
        return provider
    }

    func runAIToolForCLI(
        command: CLICommand,
        payload: CLIAIToolPayload,
        onChunk: @Sendable (String) async throws -> ()
    ) async throws
        -> CLIAIToolResult {
        let service = try resolveAIToolService(command: command, requested: payload.serviceType)
        let resolvedType = service.serviceTypeWithUniqueIdentifier()
        let sourceLanguage: TranslationLanguage
        if let raw = payload.sourceLanguage, !raw.isEmpty, raw.lowercased() != "auto" {
            sourceLanguage = TranslationLanguage.language(fromCode: raw)
        } else {
            let detected = try await LanguageDetector().detectText(payload.text)
            sourceLanguage = detected.detectedLanguage
        }

        let targetLanguage: TranslationLanguage = command == .polish
            ? sourceLanguage
            : AppConfiguration.shared.firstLanguage

        let request = TranslationRequest(
            text: payload.text,
            sourceLanguage: sourceLanguage.code,
            targetLanguage: targetLanguage.code,
            serviceType: resolvedType,
            queryType: .translation
        )

        let (output, _) = try await executeTranslation(
            service: service,
            request: request,
            stream: payload.stream,
            recordVocabulary: false,
            invocationSource: .cli,
            onChunk: onChunk
        )

        return CLIAIToolResult(
            text: output.translatedText,
            sourceLanguage: sourceLanguage.code,
            serviceType: resolvedType,
            serviceName: service.name()
        )
    }

    // MARK: - Speech (TTS)

    func speak(payload: CLISpeakPayload) async throws -> CLIActionResult {
        let text = payload.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw LocalAPIError(code: .invalidInput, message: "Text to speak cannot be empty")
        }

        let service: TTSServiceType?
        if let rawService = payload.serviceType?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawService.isEmpty {
            if rawService.lowercased() == CLISpeakPayload.miliService {
                service = .offline
            } else if let resolved = canonicalServiceTypeID(rawService),
                      let provider = QueryServiceFactory.shared.service(withTypeId: resolved),
                      let type = TTSServiceType(rawValue: provider.serviceType().rawValue) {
                service = type
            } else {
                throw LocalAPIError(
                    code: .unsupportedService,
                    message: "Unsupported TTS service: \(rawService)"
                )
            }
        } else {
            service = nil
        }

        if let rate = payload.rate, !CLISpeakPayload.rateRange.contains(rate) {
            throw LocalAPIError(code: .invalidInput, message: "--rate must be between 0.6 and 1.6.")
        }
        let voice = payload.voice.flatMap { MiliVoice(rawValue: $0.lowercased()) }
        if payload.voice != nil, service != .offline || voice == nil {
            throw LocalAPIError(code: .invalidInput, message: "Use --voice suqing, linxi or luchuan with -s mili-tts.")
        }

        let language: TranslationLanguage
        if let raw = payload.language, !raw.isEmpty, raw.lowercased() != "auto" {
            language = TranslationLanguage.language(fromCode: raw)
        } else if service == .offline || service == .apple {
            language = AppleService.shared.detectTextSync(text)
        } else {
            let detected = try await LanguageDetector().detectText(text)
            language = detected.detectedLanguage
        }

        if !payload.wait {
            await MainActor.run {
                let player = Self.cliPronunciationPlayer
                // Stop first so any prior waiting request receives its completion callback.
                player.stop()
                Self.speakSessionID = UUID()
                player.playingBlock = nil
                player.play(
                    text,
                    language: language,
                    accent: payload.accent,
                    explicitService: service,
                    rate: payload.rate,
                    voice: voice
                )
            }
            return CLIActionResult(ok: true, message: "Started playback")
        }

        @MainActor
        final class SpeakState {
            nonisolated init() {}
            var isCancelled = false
            var sessionID: UUID?
        }

        let state = SpeakState()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(), Error>) in
                Task { @MainActor in
                    if state.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    let player = Self.cliPronunciationPlayer
                    // Stop before installing our callback so prior waiters resume and isPlaying is false.
                    player.stop()

                    let sessionID = UUID()
                    state.sessionID = sessionID
                    Self.speakSessionID = sessionID

                    var resumed = false
                    let finish: () -> () = {
                        guard !resumed else { return }
                        resumed = true
                        if Self.speakSessionID == sessionID {
                            Self.cliPronunciationPlayer.playingBlock = nil
                            Self.speakSessionID = nil
                        }
                        continuation.resume()
                    }
                    player.playingBlock = { isPlaying in
                        if !isPlaying {
                            finish()
                        }
                    }
                    player.play(
                        text,
                        language: language,
                        accent: payload.accent,
                        explicitService: service,
                        rate: payload.rate,
                        voice: voice
                    )
                    if !player.isPlaying {
                        finish()
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in
                state.isCancelled = true
                if let sessionID = state.sessionID, Self.speakSessionID == sessionID {
                    Self.cliPronunciationPlayer.stop()
                }
            }
        }

        try Task.checkCancellation()
        return CLIActionResult(ok: true, message: "Finished playback")
    }

    // MARK: - History & Favorites

    func handleRecords(payload: CLIRecordsPayload) throws -> CLIRecordsResult {
        let recordType: QueryRecordManager.RecordType = payload.category == .favorites ? .favorites : .history
        let manager = QueryRecordManager.shared

        switch payload.operation {
        case .list:
            let filtered = filteredRecords(
                manager.getAllRecords(for: recordType),
                search: payload.search,
                limit: payload.limit
            )
            return CLIRecordsResult(
                category: payload.category,
                records: filtered.map(Self.recordItem(from:))
            )

        case .exportCSV:
            let filtered = filteredRecords(
                manager.getAllRecords(for: recordType),
                search: payload.search,
                limit: payload.limit
            )
            return CLIRecordsResult(
                category: payload.category,
                csv: QueryRecordCSV.encode(filtered)
            )

        case .add:
            guard let text = payload.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                throw LocalAPIError(code: .invalidInput, message: "Record text cannot be empty")
            }
            let from = payload.fromLanguage.map { TranslationLanguage.language(fromCode: $0) } ?? .auto
            let to = payload.toLanguage.map { TranslationLanguage.language(fromCode: $0) } ?? .auto
            let insertedID = manager.addRecord(
                queryText: text,
                fromLanguage: from,
                toLanguage: to,
                translatedResult: payload.translatedResult,
                to: recordType
            )
            let message = insertedID != nil ? "Added record" : "Record already exists"
            return CLIRecordsResult(
                category: payload.category,
                action: CLIActionResult(ok: true, message: message)
            )

        case .remove:
            let records = manager.getAllRecords(for: recordType)
            if let rawID = payload.id?.trimmingCharacters(in: .whitespacesAndNewlines), !rawID.isEmpty {
                guard let uuid = UUID(uuidString: rawID) else {
                    throw LocalAPIError(code: .invalidInput, message: "Invalid record UUID: \(rawID)")
                }
                let existed = records.contains { $0.id == uuid }
                manager.removeRecord(id: uuid, from: recordType)
                return CLIRecordsResult(
                    category: payload.category,
                    action: CLIActionResult(ok: existed, message: existed ? "Removed record" : "Record not found")
                )
            }
            if let text = payload.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                let matches = records.filter { $0.queryText == text }
                for record in matches {
                    manager.removeRecord(id: record.id, from: recordType)
                }
                let ok = !matches.isEmpty
                return CLIRecordsResult(
                    category: payload.category,
                    action: CLIActionResult(
                        ok: ok,
                        message: ok ? "Removed \(matches.count) record(s)" : "Record not found"
                    )
                )
            }
            throw LocalAPIError(code: .invalidInput, message: "Specify a record ID or text to remove")

        case .clear:
            manager.clearAllRecords(for: recordType)
            return CLIRecordsResult(
                category: payload.category,
                action: CLIActionResult(ok: true, message: "Cleared \(payload.category.rawValue)")
            )
        }
    }

    // MARK: - Anki

    func addToAnki(payload: CLIAnkiPayload) async throws -> CLIAnkiResult {
        let resolvedType = resolveServiceTypeID(payload.serviceType)
        guard let service = QueryServiceFactory.shared.service(withTypeId: resolvedType) else {
            throw LocalAPIError(
                code: .unsupportedService,
                message: "Unsupported service type: \(resolvedType)"
            )
        }

        try rejectUnauthorizedCLIPluginService(service)

        let (resolvedFrom, resolvedTo) = try await resolveLanguages(
            text: payload.text,
            sourceLanguage: payload.sourceLanguage,
            targetLanguage: payload.targetLanguage
        )

        let request = TranslationRequest(
            text: payload.text,
            sourceLanguage: resolvedFrom.code,
            targetLanguage: resolvedTo.code,
            serviceType: resolvedType,
            queryType: []
        )

        let (output, queryResult) = try await executeTranslation(
            service: service,
            request: request,
            stream: false,
            recordVocabulary: false,
            invocationSource: .cli,
            onChunk: { _ in }
        )

        guard let queryResult else {
            throw LocalAPIError(code: .serviceError, message: "No query result available for Anki")
        }

        let ankiAction = await addAnkiNote(result: queryResult)
        if !ankiAction.ok {
            throw LocalAPIError(code: .serviceError, message: ankiAction.message ?? "Failed to add note to Anki")
        }

        return CLIAnkiResult(
            ok: true,
            message: ankiAction.message ?? "Added to Anki",
            serviceType: resolvedType,
            translatedText: output.translatedText
        )
    }

    func addAnkiNote(result: QueryResult) async -> CLIActionResult {
        await withCheckedContinuation { continuation in
            AnkiConnectClient.shared.addNote(with: result) { success, message in
                continuation.resume(returning: CLIActionResult(ok: success, message: message))
            }
        }
    }

    func rejectUnauthorizedPluginService(_ service: QueryService, source: PluginInvocationSource) throws {
        if let pluginService = service as? PluginQueryService,
           case let .failure(authError) = PluginManager.shared.canExecute(
               pluginID: pluginService.pluginID,
               source: source
           ) {
            throw QueryError(type: .unsupportedServiceType, message: authError.localizedDescription)
        }
    }

    func rejectUnauthorizedCLIPluginService(_ service: QueryService) throws {
        if let pluginService = service as? PluginQueryService,
           case let .failure(authError) = PluginManager.shared.canExecute(
               pluginID: pluginService.pluginID,
               source: .cli
           ) {
            throw LocalAPIError(
                code: .unsupportedService,
                message: authError.localizedDescription
            )
        }
    }

    // MARK: Private

    @MainActor private static let cliPronunciationPlayer = PronunciationPlayer()
    @MainActor private static var speakSessionID: UUID?

    private static let isoTimestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private func filteredRecords(
        _ records: [QueryRecord],
        search: String?,
        limit: Int?
    )
        -> [QueryRecord] {
        var result = records
        if let search = search?.trimmingCharacters(in: .whitespacesAndNewlines), !search.isEmpty {
            let needle = search.lowercased()
            result = result.filter { record in
                record.queryText.lowercased().contains(needle)
                    || (record.translatedResult?.lowercased().contains(needle) ?? false)
            }
        }
        if let limit, limit > 0, result.count > limit {
            result = Array(result.prefix(limit))
        }
        return result
    }

    private static func recordItem(from record: QueryRecord) -> CLIRecordItem {
        CLIRecordItem(
            id: record.id.uuidString,
            queryText: record.queryText,
            fromLanguage: record.queryFromLanguage,
            toLanguage: record.queryToLanguage,
            translatedResult: record.translatedResult,
            timestamp: isoTimestampFormatter.string(from: record.timestamp)
        )
    }
}
