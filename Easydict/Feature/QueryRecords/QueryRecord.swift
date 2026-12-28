//
//  QueryRecord.swift
//  Easydict
//
//  Created by tisfeng on 2025/11/19.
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
        self.queryFromLanguage = queryFromLanguage.rawValue
        self.queryToLanguage = queryToLanguage.rawValue
        self.translatedResult = translatedResult
        self.timestamp = timestamp
    }

    // MARK: Internal

    let id: UUID
    let queryText: String
    let queryFromLanguage: String
    let queryToLanguage: String
    var translatedResult: String?
    let timestamp: Date

    static func == (lhs: QueryRecord, rhs: QueryRecord) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}
