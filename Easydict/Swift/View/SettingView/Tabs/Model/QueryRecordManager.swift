//
//  QueryRecordManager.swift
//  Easydict
//
//  Created by Copilot on 2025/11/19.
//  Copyright © 2025 izual. All rights reserved.
//

import Defaults
import Foundation

// MARK: - QueryRecordManager

/// Manages query record operations for favorites and history.
@objc
class QueryRecordManager: NSObject {
    // MARK: Internal

    /// Defines the record category stored in defaults.
    @objc
    enum RecordType: Int {
        case favorites
        case history

        // MARK: Internal

        /// Returns the defaults key for the record type.
        var storageKey: Defaults.Key<[QueryRecord]> {
            switch self {
            case .favorites:
                return Defaults.Keys.favorites
            case .history:
                return Defaults.Keys.queryHistory
            }
        }

        /// Provides the maximum number of records allowed for the type.
        var maxCount: Int? {
            switch self {
            case .favorites:
                return nil
            case .history:
                return QueryRecordManager.maxHistoryCount
            }
        }

        /// Determines how duplicates should be handled for the record type.
        var deduplicationPolicy: DeduplicationPolicy {
            switch self {
            case .favorites:
                return .skipIfExists
            case .history:
                return .moveToFront
            }
        }
    }

    /// Describes how to handle duplicate query texts when adding records.
    enum DeduplicationPolicy {
        case skipIfExists
        case moveToFront
    }

    /// Shared instance used by the app.
    @objc static let shared = QueryRecordManager()

    /// Migrates the legacy `EZConfiguration_kLocalAutoSave` preference once into
    /// `EZConfiguration_kEnableQueryRecords` when the new key has not been persisted yet.
    static func migrateQueryRecordsPreferenceIfNeeded() {
        let userDefaults = UserDefaults.standard
        let newKey = Defaults.Keys.enableQueryRecords.name
        let persistedDomain = Bundle.main.bundleIdentifier.flatMap {
            userDefaults.persistentDomain(forName: $0)
        }
        guard persistedDomain?[newKey] == nil else {
            return
        }
        let legacyKey = "EZConfiguration_kLocalAutoSave"
        let shouldEnable = userDefaults.bool(forKey: legacyKey)
        userDefaults.set(shouldEnable, forKey: newKey)
    }

    /// Use the displayed translation's language pair even if another window has since changed the selectors.
    @objc(addFavoriteFor:result:)
    func addFavorite(for model: QueryModel, result: QueryResult?) {
        let text = model.queryText
        guard MyConfiguration.shared.enableQueryRecords, !text.isEmpty else { return }
        let current = result?.queryText == text ? result : nil
        let translation = current?.textForQueryAction
        let displayed = translation?.isEmpty == false ? current : nil
        addRecord(
            queryText: text,
            fromLanguage: displayed?.from ?? model.queryFromLanguage,
            toLanguage: displayed?.to ?? model.queryTargetLanguage,
            translatedResult: translation,
            to: .favorites
        )
    }

    /// Adds a query record to the specified category.
    @objc
    func addRecord(
        queryText: String,
        fromLanguage: Language,
        toLanguage: Language,
        to type: RecordType
    ) {
        addRecord(
            queryText: queryText,
            fromLanguage: fromLanguage,
            toLanguage: toLanguage,
            translatedResult: nil,
            to: type
        )
    }

    /// Adds a query record with an optional translated result to the specified category.
    @objc
    func addRecord(
        queryText: String,
        fromLanguage: Language,
        toLanguage: Language,
        translatedResult: String?,
        to type: RecordType
    ) {
        updateRecords(for: type) { records in
            let record = makeRecord(
                queryText: queryText,
                fromLanguage: fromLanguage,
                toLanguage: toLanguage,
                translatedResult: translatedResult
            )

            switch type.deduplicationPolicy {
            case .skipIfExists:
                guard !records.contains(where: { $0.queryText == queryText }) else {
                    return false
                }
            case .moveToFront:
                records.removeAll { $0.queryText == queryText }
            }

            records.insert(record, at: 0)

            if let maxCount = type.maxCount, records.count > maxCount {
                records = Array(records.prefix(maxCount))
            }

            return true
        }
    }

    /// Updates the translated result of an existing record matched by query text.
    @objc
    func updateTranslatedResult(
        _ translatedResult: String,
        forQueryText queryText: String,
        in type: RecordType
    ) {
        updateRecords(for: type) { records in
            guard let index = records.firstIndex(where: { $0.queryText == queryText }) else {
                return false
            }
            records[index].translatedResult = translatedResult
            return true
        }
    }

    /// Removes a record by ID from the specified category.
    func removeRecord(id: UUID, from type: RecordType) {
        updateRecords(for: type) { records in
            let originalCount = records.count
            records.removeAll { $0.id == id }
            return records.count != originalCount
        }
    }

    /// Returns all records for the specified category.
    func getAllRecords(for type: RecordType) -> [QueryRecord] {
        loadRecords(for: type)
    }

    /// Clears all records for the specified category.
    func clearAllRecords(for type: RecordType) {
        saveRecords([], for: type)
    }

    /// Checks whether the given query text exists in the specified category.
    @objc
    func containsRecord(queryText: String, in type: RecordType) -> Bool {
        loadRecords(for: type).contains { $0.queryText == queryText }
    }

    // MARK: Private

    /// Maximum number of history records to keep.
    private static let maxHistoryCount = 1000

    /// Returns all records stored for the specified type.
    private func loadRecords(for type: RecordType) -> [QueryRecord] {
        Defaults[type.storageKey]
    }

    /// Saves the records for the specified type.
    private func saveRecords(_ records: [QueryRecord], for type: RecordType) {
        Defaults[type.storageKey] = records
    }

    /// Updates records for the specified type and saves when modified.
    private func updateRecords(for type: RecordType, mutate: (inout [QueryRecord]) -> Bool) {
        var records = loadRecords(for: type)
        let didChange = mutate(&records)
        if didChange {
            saveRecords(records, for: type)
        }
    }

    /// Creates a query record from the provided values.
    private func makeRecord(
        queryText: String,
        fromLanguage: Language,
        toLanguage: Language,
        translatedResult: String?
    )
        -> QueryRecord {
        QueryRecord(
            queryText: queryText,
            queryFromLanguage: fromLanguage,
            queryToLanguage: toLanguage,
            translatedResult: translatedResult
        )
    }
}
