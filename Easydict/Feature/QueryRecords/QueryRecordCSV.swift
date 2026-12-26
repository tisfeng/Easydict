//
//  QueryRecordCSV.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

enum QueryRecordCSV {
    // MARK: Internal

    /// Converts records to a CSV string.
    static func encode(_ records: [QueryRecord]) -> String {
        func languageName(_ id: String) -> String {
            TranslationLanguage(rawValue: id)?.localizedName ?? id
        }

        var rows = ["queryText,queryFromLanguage,queryToLanguage,translatedResult,timestamp"]
        rows.reserveCapacity(records.count + 1)
        for record in records {
            let timestamp = Self.exportTimestampFormatter.string(from: record.timestamp)
            let values = [
                record.queryText,
                languageName(record.queryFromLanguage),
                languageName(record.queryToLanguage),
                record.translatedResult ?? "",
                timestamp,
            ]
            rows.append(values.map(csvEscaped).joined(separator: ","))
        }
        return rows.joined(separator: "\n")
    }

    // MARK: Private

    /// Formats export timestamps in a stable format.
    private static let exportTimestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    /// Escapes a value for CSV output.
    private static func csvEscaped(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "\"", with: "\"\"")
        if value.contains("\"")
            || value.contains(",")
            || value.contains("\n")
            || value.contains("\r") {
            return "\"\(escaped)\""
        }
        return escaped
    }
}
