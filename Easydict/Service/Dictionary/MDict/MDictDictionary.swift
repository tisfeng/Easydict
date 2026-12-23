//
//  MDictDictionary.swift
//  Easydict
//
//  Created by Kuroda Kayn on 2026/05/01.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

private let maxMDictSearchIndexEntryCount = 200_000
private let maxMDictLinkResolutionDepth = 8

// MARK: - MDictDictionary

/// A loaded MDict dictionary backed by one MDX file and optional MDD resource files.
///
/// Provides word lookup returning raw HTML/text definitions, and resource resolution
/// for multimedia links found inside MDX definitions.
final class MDictDictionary: @unchecked Sendable {
    // MARK: Lifecycle

    init(mdxURL: URL, mddURLs: [URL] = [], resourceAccess: MDictResourceAccess? = nil) throws {
        self.mdxURL = mdxURL
        self.mdxReader = try MDictReader(url: mdxURL)
        self.resources = MDictResources(
            mdxURL: mdxURL,
            mddURLs: mddURLs,
            encoding: mdxReader.header.encoding,
            access: resourceAccess
        )
        self.title = mdxReader.header.title.isEmpty
            ? mdxURL.deletingPathExtension().lastPathComponent
            : mdxReader.header.title
        self.isHTML = mdxReader.header.isHTML
    }

    // MARK: Internal

    let mdxURL: URL
    let title: String
    let isHTML: Bool

    var description: String { mdxReader.header.description }

    static func decodeResourceText(_ data: Data, preferredEncoding: String.Encoding) -> String? {
        let encodings: [String.Encoding] = [
            preferredEncoding,
            .utf8,
            .utf16LittleEndian,
            .utf16BigEndian,
        ]
        var seen = Set<UInt>()
        for encoding in encodings where seen.insert(encoding.rawValue).inserted {
            guard var text = String(data: data, encoding: encoding) else { continue }
            if text.hasPrefix("\u{FEFF}") {
                text.removeFirst()
            }
            return text
        }
        return nil
    }

    static func linkedKeyword(in definition: String) -> String? {
        let prefix = "@@@LINK="
        let trimmed = definition.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(prefix) else { return nil }

        let keyword = trimmed.dropFirst(prefix.count)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return keyword.isEmpty ? nil : keyword
    }

    // MARK: - Lookup

    /// Returns the definition HTML/text for a word, or `nil` if not found.
    func lookup(_ word: String, resourceLimit: Int = .max) throws -> String? {
        lookupLock.lock()
        defer { lookupLock.unlock() }

        let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let definitions = try lookupDefinitions(for: trimmed)

        guard !definitions.isEmpty else { return nil }

        if isHTML {
            let header = mdxReader.header
            let renderer = MDictEntryRenderer(
                resources: resources,
                styleSheet: header.isCompact ? header.styleSheet : [:],
                resourceLimit: resourceLimit
            )
            return renderer.resolveLinks(in: definitions)
        }
        return definitions.joined(separator: "\n")
    }

    // MARK: Private

    private let mdxReader: MDictReader
    private let resources: MDictResources
    private let lookupLock = NSLock()
    private var searchIndex: MDictSearchIndex?

    private func lookupDefinitions(for word: String) throws -> [String] {
        try lookupDefinitions(for: word, visitedWords: [], depth: 0)
    }

    private func lookupDefinitions(
        for word: String,
        visitedWords: Set<String>,
        depth: Int
    ) throws
        -> [String] {
        let definitions = try depth == 0
            ? directLookupDefinitions(for: word)
            : exactLookupDefinitions(for: word)
        let normalizedWord = mdxReader.normalizedKey(word)
        var resolvedDefinitions: [String] = []
        for definition in definitions {
            guard let linkedKeyword = Self.linkedKeyword(in: definition),
                  depth < maxMDictLinkResolutionDepth
            else {
                resolvedDefinitions.append(definition)
                continue
            }

            let normalizedLinkedKeyword = mdxReader.normalizedKey(linkedKeyword)
            guard normalizedWord != normalizedLinkedKeyword,
                  !visitedWords.contains(normalizedLinkedKeyword)
            else {
                resolvedDefinitions.append(definition)
                continue
            }

            var nextVisitedWords = visitedWords
            nextVisitedWords.insert(normalizedWord)
            let linkedDefinitions = try lookupDefinitions(
                for: linkedKeyword,
                visitedWords: nextVisitedWords,
                depth: depth + 1
            )
            resolvedDefinitions.append(
                contentsOf: linkedDefinitions.isEmpty ? [definition] : linkedDefinitions
            )
        }
        return resolvedDefinitions
    }

    private func directLookupDefinitions(for word: String) throws -> [String] {
        var definitions = try exactLookupDefinitions(for: word)
        if !definitions.isEmpty { return definitions }

        for candidate in MDictInflection.candidates(for: word) {
            definitions = try mdxReader.lookupAll(candidate)
            if !definitions.isEmpty { return definitions }
        }

        for candidate in try fallbackSearchCandidates(for: word) {
            definitions = try mdxReader.lookupAll(candidate)
            if !definitions.isEmpty { return definitions }
        }
        return []
    }

    private func exactLookupDefinitions(for word: String) throws -> [String] {
        var definitions = try mdxReader.lookupAll(word)

        if definitions.isEmpty, !mdxReader.header.keyCaseSensitive {
            definitions = try mdxReader.lookupAll(word.lowercased())
            if definitions.isEmpty {
                definitions = try mdxReader.lookupAll(word.capitalized)
            }
        }
        return definitions
    }

    private func fallbackSearchCandidates(for word: String) throws -> [String] {
        guard mdxReader.entryCount <= maxMDictSearchIndexEntryCount else {
            return []
        }
        if searchIndex == nil {
            searchIndex = try MDictSearchIndex(
                entries: mdxReader.allKeyEntries(),
                caseSensitive: mdxReader.header.keyCaseSensitive
            )
        }
        return searchIndex?.candidates(for: word) ?? []
    }
}

// MARK: Equatable

extension MDictDictionary: Equatable {
    static func == (lhs: MDictDictionary, rhs: MDictDictionary) -> Bool {
        lhs.mdxURL == rhs.mdxURL
    }
}

// MARK: Identifiable

extension MDictDictionary: Identifiable {
    var id: URL { mdxURL }
}
