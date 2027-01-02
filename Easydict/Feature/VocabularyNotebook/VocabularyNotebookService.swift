//
//  VocabularyNotebookService.swift
//  Easydict
//
//  Created by izual on 2026/9/15.
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
import Foundation

// MARK: - VocabularyNotebookService

/// Appends one JSON object per line to `words.jsonl` for external review tools.
/// Defaults to the app's Application Support/Vocabulary folder unless the user selects a directory.
final class VocabularyNotebookService {
    // MARK: Lifecycle

    init() {}

    // MARK: Internal

    static let shared = VocabularyNotebookService()

    /// Call only after the query has completed.
    func append(queryModel: QueryModel, result: QueryResult) {
        guard Defaults[.enableVocabularyNotebook], result.error == nil else { return }

        // `result.queryText` is captured during query preprocessing. `queryModel` is
        // shared with the UI and its text can change while this result is still
        // completing, which would pair a newer input with the current result.
        let text = result.queryText
        guard !text.isEmpty else { return }
        let translatedText = result.translatedText
        let dictionaryEntry = result.dictionaryEntry
        guard dictionaryEntry != nil || translatedText?.isEmpty == false || result.htmlString?.isEmpty == false
        else { return }

        let directory = AppPathManager.current.vocabularyDirectory(customPath: Defaults[.vocabularyNotebookDirectory])

        // `result.from` / `result.to` are the resolved language pair set by
        // `prehandleQueryTextOutcome` in both the UI and HTTP query paths. Prefer them
        // over `queryModel.queryFromLanguage`, which the HTTP path does not populate.
        let sourceLanguage = result.from == .auto ? queryModel.queryFromLanguage : result.from
        let targetLanguage = result.to == .auto ? queryModel.queryTargetLanguage : result.to

        let entry = VocabularyEntry(
            text: text,
            sourceLanguage: sourceLanguage.code,
            targetLanguage: targetLanguage.code,
            translatedText: translatedText,
            timestamp: Date(),
            dictionaryEntry: dictionaryEntry
        )

        appendQueue.async { [weak self] in
            guard let self else { return }
            do {
                try Self.append(entry, to: directory)
            } catch {
                logError("Failed to append vocabulary entry: \(error)")
                NotificationCenter.default.post(
                    name: .vocabularyNotebookWriteFailed,
                    object: self,
                    userInfo: [UserInfoKey.vocabularyNotebookDirectory: directory.path]
                )
            }
        }
    }

    /// Blocks until all previously queued appends have been written to disk.
    ///
    /// Called from EasydictApp's synchronous termination handler so a query that completes right before
    /// the app quits is still persisted instead of being dropped with the process.
    func flush() {
        appendQueue.sync {}
    }

    /// Synchronously appends a single vocabulary entry to the configured (or overridden) directory.
    /// Used by controlled plugin host capabilities (`easydict.vocabulary.add`).
    func appendEntry(_ entry: VocabularyEntry, to directoryURL: URL? = nil) throws {
        let targetDirectory = directoryURL ?? AppPathManager.current.vocabularyDirectory(
            customPath: Defaults[.vocabularyNotebookDirectory]
        )
        try appendQueue.sync {
            try Self.append(entry, to: targetDirectory)
        }
    }

    // MARK: Private

    /// File name of the JSONL notebook in the selected directory.
    private static let fileName = "words.jsonl"

    /// Serializes appends so UI and HTTP writes never interleave in a single process.
    private let appendQueue = DispatchQueue(label: "com.izual.Easydict.vocabulary-notebook")

    private static func append(_ entry: VocabularyEntry, to directoryURL: URL) throws {
        try AppPathManager.current.ensureDirectoryExists(at: directoryURL)
        let fileManager = FileManager.default
        let fileURL = directoryURL.appendingPathComponent(fileName)
        if !fileManager.fileExists(atPath: fileURL.path) {
            fileManager.createFile(atPath: fileURL.path, contents: nil)
        }

        let encoder = makeEncoder()
        let data = try encoder.encode(entry)
        var line = data
        line.append(0x0A)

        let handle = try FileHandle(forUpdating: fileURL)
        defer { try? handle.close() }
        let endOffset = try handle.seekToEnd()
        // A file written by another tool may not end with a newline; insert one so the
        // appended record stays on its own JSONL line instead of concatenating with the
        // previous one.
        if endOffset > 0 {
            try handle.seek(toOffset: endOffset - 1)
            let lastByte = try handle.read(upToCount: 1)
            try handle.seekToEnd()
            if lastByte != Data([0x0A]) {
                try handle.write(contentsOf: Data([0x0A]))
            }
        }
        try handle.write(contentsOf: line)
        try handle.synchronize()
    }

    /// Builds an encoder that formats timestamps in local ISO 8601 time.
    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            // DateFormatter is not thread-safe; create a fresh instance per encode.
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = .current
            formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssXXX"
            var container = encoder.singleValueContainer()
            try container.encode(formatter.string(from: date))
        }
        return encoder
    }
}

// MARK: - VocabularyEntry

/// A single query record persisted to the vocabulary notebook JSONL file.
///
/// Wraps the resolved query metadata (`text`, language pair, translation) around an
/// optional `DictionaryEntry`. Sentence and streaming queries carry no dictionary
/// entry, so `dictionaryEntry` is `nil` for them.
struct VocabularyEntry: Codable {
    /// The query text, either a single word or a full sentence.
    var text: String
    /// BCP-47 code of the effective source language.
    var sourceLanguage: String
    /// BCP-47 code of the effective target language.
    var targetLanguage: String
    /// The translated text, if any.
    var translatedText: String?
    /// Local time when the query completed.
    var timestamp: Date
    /// Detailed dictionary data; `nil` for sentence or streaming queries.
    var dictionaryEntry: DictionaryEntry?
}
