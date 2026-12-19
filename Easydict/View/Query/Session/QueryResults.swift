//
//  QueryResults.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

/// Holds a window's ordered services and accepts output only from their current request.
@MainActor
final class QueryResults {
    // MARK: Lifecycle

    init(model: QueryModel, windowType: QueryWindowType) {
        self.model = model
        self.windowType = windowType
    }

    // MARK: Internal

    private(set) var rows: [ResultRowState] = []
    private(set) var first: ResultRowState?
    var onRefresh: ((ResultRowState, ResultGrowth) -> ())?
    var onReload: (() -> ())?
    var configureRow: ((ResultRowState) -> ())?

    var services: [QueryService] { rows.map(\.service) }

    var currentTranslation: QueryResult? {
        guard let result = first?.result, result.queryText == model.queryText else { return nil }
        return result
    }

    func install(_ services: [QueryService]) {
        model.stopAllService()
        first = nil
        history = nil
        for row in rows { retire(row) }
        let enabled = services.filter(\.enabled)
        rows = enabled.map { makeRow($0, onlyService: enabled.count == 1) }
        onReload?()
    }

    func update(_ identifier: String, autoQuery: Bool) {
        guard let index = rows.firstIndex(where: { $0.service.serviceTypeWithUniqueIdentifier() == identifier })
        else { return }
        let old = rows[index]
        guard autoQuery else {
            onRefresh?(old, .none)
            return
        }
        guard let service = storage.service(identifier, windowType: windowType) else { return }
        model.stopServiceRequest(identifier)
        retire(old)
        let row = makeRow(service, onlyService: rows.count == 1)
        rows[index] = row
        if first === old { first = row }
        service.enabledQuery = true
        onReload?()
        start(row)
    }

    func reset() {
        model.stopAllService()
        first = nil
        history = nil
        for row in rows {
            row.service.resetServiceResult()
            row.synchronize()
            onRefresh?(row, .none)
        }
    }

    func run(reusing combined: QueryService? = nil) {
        guard model.canQueryText else { return }
        history = nil
        if config.enableQueryRecords,
           let id = QueryRecordManager.shared.addRecord(
               queryText: model.queryText, fromLanguage: model.queryFromLanguage,
               toLanguage: model.queryTargetLanguage,
               to: .history
           ) {
            history = (model.queryText, id)
        }
        let plan = QueryPlan(rows: rows, reusing: combined)
        first = plan.first
        if let reused = plan.reused { storage.increaseQueryService(reused.service) }
        for row in plan.requests { start(row) }
        storage.increaseQueryCount(model.inputText)
    }

    func retry(_ row: ResultRowState) {
        guard contains(row) else { return }
        reset(row)
        row.service.enabledQuery = true
        onRefresh?(row, .none)
        start(row)
    }

    /// Retire stale work before language detection. The first chunk may still be in flight.
    func prepareExpansion(_ row: ResultRowState) -> Bool {
        let result = row.result
        if result.hasShowingResult || result.isLoading {
            guard result.queryText != model.queryText else { return false }
            reset(row)
            row.isExpanded = true
        }
        return model.canQueryText
    }

    func start(_ row: ResultRowState) {
        let service = row.service
        let active = row.result.isLoading || (service.isStream() && !row.result.isStreamFinished)
        guard service.enabledQuery, model.canQueryText, contains(row),
              !(active && row.result.queryText == model.queryText) else { return }
        let query = model.queryText
        let growth: ResultGrowth = service.deliversIncrementalTextResults ? .incremental : .batch
        let record = config.enableQueryRecords
        row.beginRequest()
        onRefresh?(row, .none)
        service.startQueryStream(model) { [weak self, weak row] result, error in
            guard let self, let row, row.result === result else { return }
            receive(row, error: error, text: query, record: record, growth: growth)
        }
        storage.increaseQueryService(service)
    }

    func combinedStateChanged(_ row: ResultRowState) {
        guard contains(row) else { return }
        row.synchronize()
        if row.result.isCombinedOCRInProgress { row.isExpanded = true }
        onRefresh?(row, .none)
    }

    func receive(_ row: ResultRowState, error: Error?, text: String, record: Bool, growth: ResultGrowth) {
        guard contains(row) else { return }
        let result = row.result
        result.error = QueryError.queryError(from: error)
        if row.service.autoConvertTraditionalChinese(), model.queryTargetLanguage == .traditionalChinese {
            result.convertToTraditionalChineseResult()
        }
        if !row.wasManuallyExpanded, !result.hasTranslatedResult, result.isWarningErrorType {
            row.isExpanded = false
        }
        if !result.isCombinedOCRInProgress {
            let awaitingStream = row.service.isStream() && !result.isStreamFinished
                && !result.hasShowingResult && result.error == nil
            result.isLoading = row.awaitingDictionary || awaitingStream
        }
        onRefresh?(row, growth)
        guard row === first, !text.isEmpty, row.consumeCompletion() else { return }
        if record, config.enableQueryRecords, let history, history.text == text,
           let translation = result.translatedText, !translation.isEmpty {
            QueryRecordManager.shared.updateTranslatedResult(translation, for: history.id, in: .history)
        }
        if result.dictionaryEntry != nil || result.translatedText?.isEmpty == false || result.htmlString?
            .isEmpty == false {
            VocabularyNotebookService.shared.append(queryModel: model, result: result)
        }
        if config.autoCopyFirstTranslatedText { row.copyWhenReady() }
    }

    func contains(_ row: ResultRowState) -> Bool {
        rows.contains { $0 === row }
    }

    // MARK: Private

    private var history: (text: String, id: UUID)?
    private let model: QueryModel
    private let windowType: QueryWindowType
    private let storage = LocalStorage.shared()
    private let config = MyConfiguration.shared

    private func makeRow(_ service: QueryService, onlyService: Bool) -> ResultRowState {
        service.windowType = windowType
        service.queryModel = model
        service.resetServiceResult()
        let row = ResultRowState(service: service, onlyService: onlyService)
        row.onChange = { [weak self, weak row] in
            guard let self, let row, contains(row) else { return }
            onRefresh?(row, .batch)
        }
        configureRow?(row)
        return row
    }

    private func reset(_ row: ResultRowState) {
        model.stopServiceRequest(row.service.serviceTypeWithUniqueIdentifier())
        row.service.resetServiceResult()
        row.synchronize()
    }

    private func retire(_ row: ResultRowState) {
        (row.service as? StreamService)?.cancelSubscribers()
        row.stopPlayback()
        row.discardDocument()
    }
}
