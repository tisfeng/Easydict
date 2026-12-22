//
//  QueryRecord.swift
//  Easydict
//
//  Created by Copilot on 2025/11/19.
//  Copyright © 2025 izual. All rights reserved.
//

import Defaults
import Foundation

// MARK: - QueryRecord

/// Represents a single query record for favorites or history
struct QueryRecord: Codable, Identifiable, Hashable, Defaults.Serializable {
    // MARK: Lifecycle

    init(
        id: UUID = UUID(),
        queryText: String,
        queryFromLanguage: TranslationLanguage,
        queryToLanguage: TranslationLanguage,
        translatedResult: String? = nil,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.queryText = queryText
        self.queryFromLanguageID = queryFromLanguage.rawValue
        self.queryToLanguageID = queryToLanguage.rawValue
        self.translatedResult = translatedResult
        self.timestamp = timestamp
    }

    // MARK: Internal

    let id: UUID
    let queryText: String
    // Preserve unknown identifiers when an older app edits a newer history or favorites list.
    let queryFromLanguageID: String
    let queryToLanguageID: String

    var translatedResult: String?
    let timestamp: Date

    var queryFromLanguage: TranslationLanguage? { TranslationLanguage(rawValue: queryFromLanguageID) }
    var queryToLanguage: TranslationLanguage? { TranslationLanguage(rawValue: queryToLanguageID) }

    static func == (lhs: QueryRecord, rhs: QueryRecord) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    // MARK: Private

    private enum CodingKeys: String, CodingKey {
        case id, queryText, translatedResult, timestamp
        case queryFromLanguageID = "queryFromLanguage"
        case queryToLanguageID = "queryToLanguage"
    }
}
