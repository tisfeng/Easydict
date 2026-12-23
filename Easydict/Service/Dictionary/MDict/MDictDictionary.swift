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
    func lookup(_ word: String) throws -> String? {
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
                styleSheet: header.isCompact ? header.styleSheet : [:]
            )
            return renderer.resolveLinks(in: definitions)
        }
        return definitions.joined(separator: "\n")
    }

    /// Returns raw binary data for a resource key (used by MDD files).
    func lookupResource(_ key: String) throws -> Data? {
        lookupLock.lock()
        defer { lookupLock.unlock() }

        return try resources.lookupResource(key)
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

// MARK: - MDictEntryRenderer

/// State that must never carry over from one lookup to the next.
private final class MDictEntryRenderer {
    // MARK: Lifecycle

    init(resources: MDictResources, styleSheet: [String: MDictStyleTagPair]) {
        self.resources = resources
        self.styleSheet = styleSheet
    }

    // MARK: Internal

    func resolveLinks(in records: [String]) -> String {
        var result = records
            .map { expandCompactPlaceholders(in: $0) }
            .joined(separator: "\n")
        result = result.replacingOccurrences(
            of: "entry://",
            with: "mdict-entry://",
            options: .caseInsensitive
        )
        result = replaceScriptMedia(in: replaceScriptLinks(in: result))
        // Resolve document URLs before inserting external CSS so each URL sees only its own directory.
        result = replaceCSSResources(in: result)
        result = replaceStylesheetLinks(in: result)
        result = replaceMediaTags(in: result)
        result = replaceAudioConstructors(in: result)
        result = replaceSoundLinks(in: result)
        if !didInlineBaseStylesheet, let css = resources.baseStylesheet {
            result = "<style>\(replaceCSSResources(in: css))</style>\(result)"
        }
        return result
    }

    // MARK: Private

    private static let soundLinkRegex = makeRegex(
        "(?i)(?<![A-Za-z0-9_-])(?:mdict-sound|sound)://([^\"'\\s)<>]+)"
    )
    private static let scriptBodyRegex = makeRegex(#"(?is)<script\b[^>]*>(.*?)</script\s*>"#)
    private static let mediaAssignmentRegex =
        makeRegex(#"((?:\.\s*(?:src|poster)|(?<![\w$])src)\s*=\s*["'])([^"']+)(["'])"#)
    // Skip comments and raw text, and keep quoted '>' characters inside the opening tag.
    private static let mediaTagRegex = makeRegex(
        #"(?is)<!--.*?-->|<(script|style)\b[^>]*>.*?</\1\s*>|<([a-z][\w:-]*)(?:[^>"']++|"[^"]*"|'[^']*')*>"#
    )
    private static let attributeRegex = makeRegex(#"(?is)\s+([\w:-]+)\s*=\s*(["'])(.*?)\2"#)
    private static let mediaElements: Set<String> = ["img", "source", "audio", "video", "track", "input", "embed"]
    private static let sourceSetRegex = makeRegex("(?i)(srcset\\s*=\\s*[\"'])([^\"']+)([\"'])")
    private static let stylesheetLinkRegex = makeRegex(
        "(?is)<!--.*?-->|<(?:script|style)\\b[^>]*>.*?</(?:script|style)\\s*>|"
            + "<link\\b(?=[^>]*\\brel\\s*=\\s*[\"']?stylesheet[\"']?)[^>]*\\bhref\\s*=\\s*[\"']([^\"']+)[\"'][^>]*>"
    )
    private static let scriptLinkRegex = makeRegex(
        "(?is)<script\\b([^>]*?)\\bsrc\\s*=\\s*[\"']([^\"']+)[\"']([^>]*)>\\s*</script>"
    )
    private static let nonceAttributeRegex = makeRegex(
        "(?i)\\s*\\bnonce\\s*=\\s*([\"'])[^\"']*\\1"
    )
    private static let cssURLRegex = makeRegex("(?i)(url\\([\"']?)([^\"')]+)([\"']?\\))")
    private static let audioConstructorRegex = makeRegex("(?i)new\\s+Audio\\((.*?)\\)")
    /// `` `n` `` placeholders used by `Compact` dictionaries.
    private static let compactPlaceholderRegex = makeRegex("`(\\d+)`")

    private let resources: MDictResources
    private let styleSheet: [String: MDictStyleTagPair]
    private var budget = MDictResourceBudget()
    private var didInlineBaseStylesheet = false

    private static func javaScriptStringLiteral(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        return "'\(escaped)'"
    }

    private static func makeRegex(_ pattern: String) -> NSRegularExpression {
        do {
            return try NSRegularExpression(pattern: pattern)
        } catch {
            preconditionFailure("Invalid MDict regex: \(pattern)")
        }
    }

    private static func escapeInlineScript(_ script: String) -> String {
        script.replacingOccurrences(
            of: "</script",
            with: "<\\/script",
            options: .caseInsensitive
        )
    }

    private static func preservedScriptAttributes(_ raw: String) -> String {
        let range = NSRange(raw.startIndex..., in: raw)
        let stripped = nonceAttributeRegex.stringByReplacingMatches(
            in: raw,
            range: range,
            withTemplate: ""
        )
        let trimmed = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "" : " \(trimmed)"
    }

    private func dataURI(for key: String, relativeTo directory: String? = nil) -> String? {
        resources.dataURI(for: key, relativeTo: directory, budget: &budget)
    }

    /// Expand each record separately so a pending tag cannot wrap the next record.
    private func expandCompactPlaceholders(in html: String) -> String {
        guard !styleSheet.isEmpty, html.contains("`") else { return html }

        let markers = Self.compactPlaceholderRegex.matches(
            in: html,
            range: NSRange(html.startIndex..., in: html)
        )
        guard !markers.isEmpty else { return html }

        var result = ""
        var cursor = html.startIndex
        var pendingPair: MDictStyleTagPair?

        for marker in markers {
            guard let markerRange = Range(marker.range, in: html),
                  let numberRange = Range(marker.range(at: 1), in: html),
                  let pair = styleSheet[String(html[numberRange])]
            else { continue }

            let segment = html[cursor ..< markerRange.lowerBound]
            result += pendingPair.map { $0.open + segment + $0.close } ?? segment
            pendingPair = pair
            cursor = markerRange.upperBound
        }

        let tail = html[cursor...]
        result += pendingPair.map { $0.open + tail + $0.close } ?? tail
        return result
    }

    private func replaceCSSResources(in html: String, baseDirectory: String? = nil) -> String {
        replaceMatches(
            in: html,
            regex: Self.cssURLRegex
        ) { match, source in
            guard let prefixRange = Range(match.range(at: 1), in: source),
                  let keyRange = Range(match.range(at: 2), in: source),
                  let suffixRange = Range(match.range(at: 3), in: source)
            else { return nil }

            let key = String(source[keyRange])
            guard shouldResolveResource(key),
                  let dataURI = dataURI(for: key, relativeTo: baseDirectory)
            else { return nil }

            return "\(source[prefixRange])\(dataURI)\(source[suffixRange])"
        }
    }

    private func replaceSoundLinks(in html: String) -> String {
        replaceMatches(
            in: html,
            regex: Self.soundLinkRegex
        ) { match, source in
            guard let keyRange = Range(match.range(at: 1), in: source) else { return nil }
            return dataURI(for: String(source[keyRange]))
        }
    }

    /// Resolve literal media assignments in inline and companion scripts, leaving the opening tag alone.
    private func replaceScriptMedia(in html: String) -> String {
        replaceMatches(in: html, regex: Self.scriptBodyRegex) { match, source in
            guard let full = Range(match.range, in: source),
                  let body = Range(match.range(at: 1), in: source)
            else { return nil }
            let rewritten = replaceResourceAttributes(in: String(source[body]), regex: Self.mediaAssignmentRegex)
            guard rewritten != source[body] else { return nil }
            return String(source[full.lowerBound ..< body.lowerBound]) + rewritten +
                source[body.upperBound ..< full.upperBound]
        }
    }

    // A <script src> rejected by the script loader must never be retried as a media reference.
    private func replaceMediaTags(in html: String) -> String {
        replaceMatches(in: html, regex: Self.mediaTagRegex) { match, source in
            guard let range = Range(match.range, in: source),
                  let name = Range(match.range(at: 2), in: source) else { return nil }
            let media = Self.mediaElements.contains(source[name].lowercased())
            let openingTag = String(source[range])
            let rewritten = replaceMatches(in: openingTag, regex: Self.attributeRegex) { attribute, tag in
                guard let full = Range(attribute.range, in: tag),
                      let key = Range(attribute.range(at: 1), in: tag),
                      let value = Range(attribute.range(at: 3), in: tag) else { return nil }
                let name = tag[key].lowercased()
                let raw = String(tag[value])
                let replacement: String
                if name.hasPrefix("on") {
                    replacement = replaceResourceAttributes(in: raw, regex: Self.mediaAssignmentRegex)
                } else if name == "data-srcset" || (media && name == "srcset") {
                    return replaceSourceSets(in: String(tag[full]))
                } else {
                    guard name == "data-src" || name == "data-poster" || (media && ["src", "poster"].contains(name)),
                          shouldResolveResource(raw), let uri = dataURI(for: raw) else { return nil }
                    replacement = uri
                }
                return String(tag[full.lowerBound ..< value.lowerBound]) + replacement
                    + String(tag[value.upperBound ..< full.upperBound])
            }
            return rewritten == openingTag ? nil : rewritten
        }
    }

    private func replaceResourceAttributes(in html: String, regex: NSRegularExpression) -> String {
        replaceMatches(
            in: html,
            regex: regex
        ) { match, source in
            guard let prefixRange = Range(match.range(at: 1), in: source),
                  let keyRange = Range(match.range(at: 2), in: source),
                  let suffixRange = Range(match.range(at: 3), in: source)
            else { return nil }

            let key = String(source[keyRange])
            guard shouldResolveResource(key),
                  let dataURI = dataURI(for: key)
            else { return nil }

            return "\(source[prefixRange])\(dataURI)\(source[suffixRange])"
        }
    }

    private func replaceSourceSets(in html: String) -> String {
        replaceMatches(
            in: html,
            regex: Self.sourceSetRegex
        ) { match, source in
            guard let prefixRange = Range(match.range(at: 1), in: source),
                  let valueRange = Range(match.range(at: 2), in: source),
                  let suffixRange = Range(match.range(at: 3), in: source)
            else { return nil }

            var remaining = source[valueRange]
            var rewritten = ""
            while !remaining.isEmpty {
                let separators = remaining.prefix { $0.isWhitespace || $0 == "," }
                rewritten += separators
                remaining = remaining.dropFirst(separators.count)

                // A data URL contains a comma between its metadata and payload.
                let isData = remaining.prefix(5).lowercased() == "data:"
                let token = remaining.prefix { !$0.isWhitespace && (isData || $0 != ",") }
                let key = String(token)
                rewritten += shouldResolveResource(key) ? dataURI(for: key) ?? key : key
                remaining = remaining.dropFirst(token.count)
                if token.last != "," {
                    let descriptors = remaining.prefix { $0 != "," }
                    rewritten += descriptors
                    remaining = remaining.dropFirst(descriptors.count)
                }
            }
            return "\(source[prefixRange])\(rewritten)\(source[suffixRange])"
        }
    }

    private func replaceStylesheetLinks(in html: String) -> String {
        replaceMatches(
            in: html,
            regex: Self.stylesheetLinkRegex
        ) { match, source in
            guard let keyRange = Range(match.range(at: 1), in: source) else { return nil }
            let key = String(source[keyRange])
            guard shouldResolveResource(key),
                  let sheet = resources.stylesheet(for: key)
            else { return nil }

            if sheet.isBaseFile { didInlineBaseStylesheet = true }
            let css = replaceCSSResources(in: sheet.text, baseDirectory: sheet.directory)
            return "<style>\(css)</style>"
        }
    }

    private func replaceScriptLinks(in html: String) -> String {
        replaceMatches(
            in: html,
            regex: Self.scriptLinkRegex
        ) { match, source in
            guard let prefixRange = Range(match.range(at: 1), in: source),
                  let keyRange = Range(match.range(at: 2), in: source),
                  let suffixRange = Range(match.range(at: 3), in: source)
            else { return nil }
            let key = String(source[keyRange])
            guard shouldResolveResource(key),
                  let script = resources.scriptText(for: key)
            else { return nil }

            let attributes = Self.preservedScriptAttributes(
                "\(source[prefixRange])\(source[suffixRange])"
            )
            return "<script\(attributes) nonce=\"easydict-mdict\">"
                + "\(Self.escapeInlineScript(script))</script>"
        }
    }

    private func replaceAudioConstructors(in html: String) -> String {
        replaceMatches(
            in: html,
            regex: Self.audioConstructorRegex
        ) { match, source in
            guard let argumentRange = Range(match.range(at: 1), in: source) else { return nil }
            let rawArgument = String(source[argumentRange])
            let key = rawArgument
                .replacingOccurrences(of: "&quot;", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            guard shouldResolveResource(key),
                  let dataURI = dataURI(for: key)
            else { return nil }

            return "new Audio(\(Self.javaScriptStringLiteral(dataURI)))"
        }
    }

    private func replaceMatches(
        in html: String,
        regex: NSRegularExpression,
        replacement: (NSTextCheckingResult, String) -> String?
    )
        -> String {
        var result = html
        let matches = regex.matches(
            in: result,
            range: NSRange(result.startIndex..., in: result)
        )
        for match in matches.reversed() {
            guard let fullRange = Range(match.range, in: result),
                  let replacementText = replacement(match, result)
            else { continue }
            result.replaceSubrange(fullRange, with: replacementText)
        }
        return result
    }

    private func shouldResolveResource(_ key: String) -> Bool {
        let lowercased = key.lowercased()
        return !lowercased.hasPrefix("data:")
            && !lowercased.hasPrefix("http://")
            && !lowercased.hasPrefix("https://")
            && !lowercased.hasPrefix("file:")
            && !lowercased.hasPrefix("about:")
            && !lowercased.hasPrefix("#")
            && !lowercased.hasPrefix("mdict-entry://")
            && !lowercased.hasPrefix("x-dictionary:")
    }
}
