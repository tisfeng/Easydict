//
//  MDictDictionary.swift
//  Easydict
//
//  Created by Kuroda Kayn on 2026/05/01.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

private let maxMDictCachedDataURIBytes = 32 * 1024 * 1024
private let maxMDictCachedSingleDataURIBytes = 8 * 1024 * 1024
/// Per-media data URI budgets.
///
/// Dictionaries put images and audio in one entry, and the resolution pipeline
/// reaches images before `sound://` links. A single shared pool let a page of
/// illustrations consume the whole allowance, which left audio anchors with an
/// unplayable `sound://` href. Images and audio now hold separate allowances.
private let imageDataURIBytesPerLookup = 1536 * 1024
private let audioDataURIBytesPerLookup = 2048 * 1024
private let otherDataURIBytesPerLookup = 512 * 1024
/// Fonts keep their own allowance instead of sharing the small `other` pool.
///
/// A webfont is a single large file that used to fit the shared 1.5 MB allowance.
/// Moving it into `other` shrank the ceiling to 512 KB and silently dropped fonts
/// that previously inlined, leaving a raw URL that the page cannot load.
private let fontDataURIBytesPerLookup = 1536 * 1024

/// Extensions a sidecar file may declare before its bytes are read from disk.
///
/// The MDX directory is user-controlled: a dictionary imported from Downloads sits
/// next to whatever else that folder holds. Resolving `url(secret.txt)` would embed
/// those bytes as a data URI, and an entry that ships an inline script can read the
/// embedded payload back out and navigate to an attacker URL, so an unrestricted
/// sidecar read turns "import a dictionary" into "grant read access to the whole
/// folder". Only asset types a dictionary legitimately needs are listed, matching
/// the allowlist `AppleDictionary` already applies.
private let allowedSidecarExtensions: Set<String> = [
    // Images
    "apng", "avif", "bmp", "gif", "ico", "jpeg", "jpg", "png", "svg", "webp",
    // Audio
    "aac", "m4a", "mp3", "oga", "ogg", "wav",
    // Video
    "m4v", "mov", "mp4", "ogv", "webm",
    // Fonts
    "otf", "ttf", "woff", "woff2",
    // Stylesheets and scripts
    "css", "js",
]
private let maxMDictResolvedDataURICountPerLookup = 96
private let maxMDictCachedCSSBytes = 4 * 1024 * 1024
private let maxMDictCachedCSSEntryBytes = 2 * 1024 * 1024
private let maxMDictMissingResourceCount = 512
private let maxMDictSearchIndexEntryCount = 200_000
private let maxMDictLinkResolutionDepth = 8

// MARK: - MDictDictionary

/// A loaded MDict dictionary backed by one MDX file and optional MDD resource files.
///
/// Provides word lookup returning raw HTML/text definitions, and resource resolution
/// for multimedia links found inside MDX definitions.
final class MDictDictionary: @unchecked Sendable {
    // MARK: Lifecycle

    init(mdxURL: URL, mddURLs: [URL] = []) throws {
        self.mdxURL = mdxURL
        self.mdxReader = try MDictReader(url: mdxURL)
        self.mddURLs = mddURLs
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

    /// Parsed MDX header, including the `Compact` flag and `StyleSheet` expansion table.
    var header: MDictHeader { mdxReader.header }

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
            return resolveLinks(in: definitions)
        }
        return definitions.joined(separator: "\n")
    }

    /// Returns raw binary data for a resource key (used by MDD files).
    func lookupResource(_ key: String) throws -> Data? {
        lookupLock.lock()
        defer { lookupLock.unlock() }

        let candidates = resourceKeyCandidates(for: key)
        for reader in loadedMDDReaders() {
            for candidate in candidates {
                if let data = try reader.lookupData(for: candidate) {
                    return data
                }
            }
        }
        return nil
    }

    // MARK: Private

    private static let soundLinkRegex = makeRegex(
        "(?i)(?<![A-Za-z0-9_-])(?:mdict-sound|sound)://([^\"'\\s)<>]+)"
    )
    private static let resourceAttributeRegex = makeRegex("(?i)((?:src|poster)\\s*=\\s*[\"'])([^\"']+)([\"'])")
    private static let sourceSetRegex = makeRegex("(?i)(srcset\\s*=\\s*[\"'])([^\"']+)([\"'])")
    private static let stylesheetLinkRegex = makeRegex(
        "(?is)<link\\b(?=[^>]*\\brel\\s*=\\s*[\"']?stylesheet[\"']?)[^>]*\\bhref\\s*=\\s*[\"']([^\"']+)[\"'][^>]*>"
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

    private let mdxReader: MDictReader
    private let mddURLs: [URL]
    private let lookupLock = NSRecursiveLock()
    private var cachedMDDReaders: [MDictReader]?
    private var cachedDataURIs: [String: String] = [:]
    private var dataURICacheOrder: [String] = []
    private var dataURICacheBytes = 0
    private var cachedStylesheets: [String: String] = [:]
    /// Sidecar path each cached stylesheet was read from. Absent when the entry came
    /// from the MDD, which must not suppress the base-name fallback.
    private var stylesheetSidecarPaths: [String: String] = [:]
    private var stylesheetCacheOrder: [String] = []
    private var stylesheetCacheBytes = 0
    private var missingResourceKeys = Set<String>()
    private var missingResourceOrder: [String] = []
    private var searchIndex: MDictSearchIndex?
    private var dataURIBudgetMissCount = 0
    /// Charged budgets per media kind, keyed by ``dataURIBudgetKind(for:)``.
    ///
    /// A single shared pool let whichever media kind the pipeline reaches first
    /// consume the whole allowance. LDOCE6 resolves the speaker icons of all 39
    /// `challenge` anchors before `replaceSoundLinks` runs, so images exhausted the
    /// budget and 10 anchors kept an unplayable `sound://` href. Each kind now has
    /// its own count and byte allowance.
    private var chargedCounts: [String: Int] = [:]
    private var chargedBytes: [String: Int] = [:]
    private var cachedLocalStylesheet: String?
    /// Base-name stylesheet URL, resolved once. File existence is a property of the
    /// dictionary rather than of one lookup, so it is safe to keep across lookups and
    /// saves a file system probe on every entry.
    private var localStylesheetURL: URL?
    private var didProbeLocalStylesheet = false
    /// Sidecar paths inlined during the current lookup, either through a `<link>` / `<script src>` reference
    /// or through a binary resource attribute. Reset by `resolveLinks(in:)`.
    ///
    /// Prevents the base-name stylesheet fallback from injecting a file that the entry
    /// already referenced. The scope is one lookup because whether an entry carries the
    /// `<link>` varies per record.
    private var inlinedSidecarPaths = Set<String>()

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

    /// Returns the directory portion of a resource key, or `nil` when the key has
    /// none (a sibling of the MDX, the common case).
    private static func directoryPath(ofKey key: String) -> String? {
        let relativePath = (key.removingPercentEncoding ?? key)
            .components(separatedBy: CharacterSet(charactersIn: "?#"))
            .first?
            .replacingOccurrences(of: "\\", with: "/") ?? key
        let directory = (relativePath as NSString).deletingLastPathComponent
        guard !directory.isEmpty, directory != ".", !directory.hasPrefix("/") else { return nil }
        return directory
    }

    /// Resolves `.` and `..` segments in a resource path, or `nil` when the path
    /// climbs above the archive root.
    private static func standardizedResourcePath(_ path: String) -> String? {
        var segments: [String] = []
        for segment in path.replacingOccurrences(of: "\\", with: "/")
            .components(separatedBy: "/") {
            switch segment {
            case "", ".":
                continue
            case "..":
                guard !segments.isEmpty else { return nil }
                segments.removeLast()
            default:
                segments.append(segment)
            }
        }
        return segments.joined(separator: "/")
    }

    private func loadedMDDReaders() -> [MDictReader] {
        if let cachedMDDReaders {
            return cachedMDDReaders
        }

        let readers = mddURLs.compactMap { url in
            do {
                return try MDictReader(url: url)
            } catch {
                logError("MDictDictionary: failed to load MDD \(url.path): \(error)")
                return nil
            }
        }
        cachedMDDReaders = readers
        return readers
    }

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

    private func resourceKeyCandidates(for key: String) -> [String] {
        let decoded = (key.removingPercentEncoding ?? key)
            .components(separatedBy: CharacterSet(charactersIn: "?#"))
            .first ?? key
        // A stylesheet in `css/` may reference `url(../images/icon.png)`. The archive
        // stores that as `\images\icon.png`, and `matchingEntries` compares keys
        // exactly, so forwarding the unstandardized path would never match. Resolve
        // `.` and `..` here, the single entry point for archive lookups, rather than
        // only for keys that happen to carry a base directory.
        guard let standardized = Self.standardizedResourcePath(decoded) else { return [] }
        let normalized = standardized.replacingOccurrences(of: "/", with: "\\")
        let withoutSlash = normalized.hasPrefix("\\")
            ? String(normalized.dropFirst())
            : normalized
        let withSlash = normalized.hasPrefix("\\") ? normalized : "\\\(normalized)"
        var seen = Set<String>()
        return [standardized, normalized, withSlash, withoutSlash]
            .filter { seen.insert($0).inserted }
    }

    /// - Parameter baseDirectory: Directory the referencing document was loaded from,
    ///   relative to the MDX directory. Stylesheets loaded from a sidecar subdirectory
    ///   resolve their `url(...)` targets against that subdirectory.
    private func dataURI(for key: String, relativeTo baseDirectory: String? = nil) -> String? {
        // Two stylesheets in different directories may both reference `url(icon.png)`
        // and mean different files. The resolved directory therefore belongs to the
        // cache identity, for the positive cache and the negative cache alike; with a
        // bare key the second stylesheet would either receive the first one's data URI
        // or be skipped because the first directory happened to miss.
        let cacheKey = resourceCacheKey(for: key, relativeTo: baseDirectory)
        if let cached = cachedDataURIs[cacheKey] {
            guard reserveDataURIBudget(
                bytes: cached.utf8.count,
                mimeType: mimeType(for: key)
            ) else {
                dataURIBudgetMissCount += 1
                return nil
            }
            markDataURICacheHit(cacheKey)
            return cached
        }
        guard !missingResourceKeys.contains(cacheKey),
              let data = resourceData(for: key, relativeTo: baseDirectory),
              !data.isEmpty
        else {
            markMissingResource(cacheKey)
            return nil
        }

        let mimeType = mimeType(for: key)
        let bytes = dataURIByteCount(dataByteCount: data.count, mimeType: mimeType)
        guard reserveDataURIBudget(bytes: bytes, mimeType: mimeType) else {
            dataURIBudgetMissCount += 1
            return nil
        }

        let dataURI = "data:\(mimeType);base64,\(data.base64EncodedString())"
        cacheDataURI(dataURI, for: cacheKey)
        return dataURI
    }

    /// Groups resources so that one media kind cannot starve another.
    private func dataURIBudgetKind(for mimeType: String) -> String {
        if mimeType.hasPrefix("image/") { return "image" }
        if mimeType.hasPrefix("audio/") || mimeType.hasPrefix("video/") { return "audio" }
        // Fonts get their own pool. Charging them to `other` would cut the allowance
        // from the former shared 1.5 MB to 512 KB and drop an encoded webfont that
        // used to load, leaving a raw URL that the nil base URL and CSP cannot serve.
        if mimeType.hasPrefix("font/") { return "font" }
        return "other"
    }

    private func dataURIBudgetLimit(for kind: String) -> Int {
        switch kind {
        case "image": return imageDataURIBytesPerLookup
        case "audio": return audioDataURIBytesPerLookup
        case "font": return fontDataURIBytesPerLookup
        default: return otherDataURIBytesPerLookup
        }
    }

    /// Reserves budget for one data URI reference within its media kind.
    ///
    /// Budgets are per media kind so that a page of illustrations cannot starve the
    /// audio anchors resolved after them. References are charged individually, which
    /// keeps the rendered HTML bounded even when an entry repeats one resource.
    private func reserveDataURIBudget(bytes: Int, mimeType: String) -> Bool {
        let kind = dataURIBudgetKind(for: mimeType)
        guard bytes <= maxMDictCachedSingleDataURIBytes,
              (chargedCounts[kind] ?? 0) < maxMDictResolvedDataURICountPerLookup,
              (chargedBytes[kind] ?? 0) + bytes <= dataURIBudgetLimit(for: kind)
        else { return false }

        chargedCounts[kind, default: 0] += 1
        chargedBytes[kind, default: 0] += bytes
        return true
    }

    private func dataURIByteCount(dataByteCount: Int, mimeType: String) -> Int {
        let base64ByteCount = ((dataByteCount + 2) / 3) * 4
        return "data:\(mimeType);base64,".utf8.count + base64ByteCount
    }

    /// Returns resource bytes, preferring the MDD archives and falling back to a
    /// sidecar file stored next to the MDX.
    ///
    /// Some dictionaries reference their stylesheet, script, image, or audio as a
    /// plain relative path while shipping it beside the MDX instead of inside the
    /// MDD. Every resource path uses this lookup: the rendered page has no base URL
    /// and a CSP that only permits `data:` and `blob:`, so a resource that stays a
    /// relative URL cannot load at all.
    private func resourceData(for key: String, relativeTo baseDirectory: String? = nil) -> Data? {
        resourceBytes(for: key, relativeTo: baseDirectory)?.data
    }

    /// Returns the bytes for `key` together with where they came from.
    ///
    /// The origin is not derivable by asking whether a same-named sidecar exists: an
    /// archive record can shadow a sibling file, and a caller that guessed "sidecar"
    /// from the file's presence would suppress the base-name fallback for content that
    /// actually came from the MDD.
    private func resourceBytes(
        for key: String,
        relativeTo baseDirectory: String? = nil
    )
        -> (data: Data, fromSidecar: Bool)? {
        // A stylesheet in `css/` that references `url(icon.png)` means `\css\icon.png`
        // inside the MDD, not the root `\icon.png`. The directory therefore has to
        // qualify the archive lookup as well; resolving only the sidecar fallback
        // against it would miss every packed asset in a subdirectory.
        // Try the directory-qualified key first, then the bare one: archives in the
        // wild store a subdirectory stylesheet's assets either as `\css\icon.png` or
        // flattened to `\icon.png`, and both packagings are common.
        var archiveKeys = [key]
        if let baseDirectory, !baseDirectory.isEmpty {
            // MDD entries are Windows-style paths, so qualify with a backslash.
            archiveKeys.insert(baseDirectory + "\\" + key, at: 0)
        }
        for archiveKey in archiveKeys {
            if let data = try? lookupResource(archiveKey), !data.isEmpty {
                return (data, false)
            }
        }
        guard let data = sidecarResource(for: key, relativeTo: baseDirectory) else { return nil }
        return (data, true)
    }

    /// Reads a sidecar file referenced by an entry from the MDX directory.
    ///
    /// Keys that resolve outside the directory are rejected, including absolute
    /// paths and symlinks that point elsewhere, so a dictionary cannot use a
    /// resource reference to read arbitrary local files.
    private func sidecarResource(for key: String, relativeTo baseDirectory: String? = nil) -> Data? {
        guard let candidate = sidecarURL(for: key, relativeTo: baseDirectory) else { return nil }
        guard let size = try? candidate.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0, size <= maxMDictCachedSingleDataURIBytes
        else { return nil }

        guard let data = try? Data(contentsOf: candidate), !data.isEmpty else { return nil }
        inlinedSidecarPaths.insert(candidate.path)
        return data
    }

    /// Resolves a resource key to a file inside the MDX directory, or `nil` when the
    /// key would escape it or names a file type a dictionary has no use for.
    ///
    /// Two separate limits apply. The path must stay inside the MDX directory so a
    /// reference cannot reach the rest of the disk, and the extension must be a known
    /// asset type so it cannot reach the rest of the containing folder either. The
    /// second limit matters because the folder is user-controlled: an untrusted MDX
    /// downloaded into Downloads sits beside unrelated files, and embedding one as a
    /// data URI would hand its bytes to the entry's own script.
    private func sidecarURL(for key: String, relativeTo baseDirectory: String? = nil) -> URL? {
        let decoded = (key.removingPercentEncoding ?? key)
            .components(separatedBy: CharacterSet(charactersIn: "?#"))
            .first ?? key
        let relativePath = decoded.replacingOccurrences(of: "\\", with: "/")
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/") else { return nil }
        let pathExtension = URL(fileURLWithPath: relativePath).pathExtension.lowercased()
        guard allowedSidecarExtensions.contains(pathExtension) else { return nil }

        let directory = mdxURL.deletingLastPathComponent().resolvingSymlinksInPath()
        // A path in a subdirectory stylesheet is relative to that subdirectory; the
        // guard below still applies to the MDX directory, so `css/../x.png` stays
        // inside the dictionary and `css/../../x.png` is rejected.
        let resolvedBase = baseDirectory.map {
            directory.appendingPathComponent($0, isDirectory: true)
        } ?? directory
        let candidate = resolvedBase
            .appendingPathComponent(relativePath)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        guard candidate.path.hasPrefix(directory.path + "/") else { return nil }
        return candidate
    }

    private func stylesheetText(for key: String) -> String? {
        let cacheKey = resourceCacheKey(for: key)
        if let cached = cachedStylesheets[cacheKey] {
            markStylesheetCacheHit(cacheKey)
            // The stylesheet cache outlives one lookup, so record this lookup's
            // reference explicitly; otherwise the base-name fallback would inject
            // the same file a second time. Only a stylesheet that really came from the
            // sidecar counts: an MDD record with the same key must not suppress the
            // local fallback, or identical queries would render differently once the
            // cache warms.
            if let sidecarPath = stylesheetSidecarPaths[cacheKey] {
                inlinedSidecarPaths.insert(sidecarPath)
            }
            return cached
        }
        // The directory belongs to the reference, not to where the bytes came from: a
        // stylesheet at `css/theme.css` resolves `url(icon.png)` against `css/`
        // whether the archive or a sidecar supplied the file. Deriving it from the key
        // keeps both sources consistent; probing the sidecar would leave an
        // MDD-provided stylesheet without a directory and miss its sibling assets.
        let baseDirectory = Self.directoryPath(ofKey: key)

        guard !missingResourceKeys.contains(cacheKey),
              // The stylesheet's own key is already MDX-relative (`css/theme.css`), so
              // it must be resolved without the directory that key implies; passing it
              // would look for `css/css/theme.css`. The directory applies only to the
              // `url(...)` targets inside the stylesheet.
              let resource = resourceBytes(for: key),
              let css = Self.decodeResourceText(
                  resource.data,
                  preferredEncoding: mdxReader.header.encoding
              )
        else {
            markMissingResource(cacheKey)
            return nil
        }

        // Only a stylesheet that really came from disk suppresses the base-name
        // fallback for this lookup; an MDD record with the same key must not.
        let sidecarPath = resource.fromSidecar ? sidecarURL(for: key)?.path : nil

        let budgetMissCount = dataURIBudgetMissCount
        let resolvedCSS = replaceCSSResources(in: css, baseDirectory: baseDirectory)
        if budgetMissCount == dataURIBudgetMissCount {
            cacheStylesheet(resolvedCSS, for: cacheKey, sidecarPath: sidecarPath)
        }
        return resolvedCSS
    }

    private func localStylesheetText() -> String? {
        let cssURL = mdxURL.deletingPathExtension().appendingPathExtension("css")
        let cssPath = cssURL.resolvingSymlinksInPath().path
        // The entry already referenced this file through `<link href>`; injecting it
        // again as a base-name fallback would duplicate every rule in the stylesheet.
        //
        // This check is per lookup: whether an entry carries the `<link>` varies per
        // record, so a decision cached on the dictionary would let the first entry
        // decide for every later entry.
        guard !inlinedSidecarPaths.contains(cssPath) else { return nil }

        if !didProbeLocalStylesheet {
            didProbeLocalStylesheet = true
            if FileManager.default.fileExists(atPath: cssURL.path) {
                localStylesheetURL = cssURL
            }
        }
        guard let cssURL = localStylesheetURL else { return nil }

        if let cachedLocalStylesheet { return cachedLocalStylesheet }
        guard let data = try? Data(contentsOf: cssURL),
              let css = Self.decodeResourceText(data, preferredEncoding: mdxReader.header.encoding)
        else { return nil }

        let budgetMissCount = dataURIBudgetMissCount
        let resolvedCSS = replaceCSSResources(in: css)
        if budgetMissCount == dataURIBudgetMissCount {
            cachedLocalStylesheet = resolvedCSS
        }
        return resolvedCSS
    }

    private func scriptText(for key: String) -> String? {
        guard let data = resourceData(for: key) else { return nil }
        return Self.decodeResourceText(data, preferredEncoding: mdxReader.header.encoding)
    }

    private func mimeType(for key: String) -> String {
        let path = (key.removingPercentEncoding ?? key)
            .components(separatedBy: CharacterSet(charactersIn: "?#"))
            .first ?? key
        switch URL(fileURLWithPath: path).pathExtension.lowercased() {
        case "apng":
            return "image/apng"
        // BMP and ICO are images too. Left unmapped they fall through to
        // `application/octet-stream`, land in the small `other` pool, and an encoded
        // image between 512 KiB and the 1.5 MiB image ceiling stops inlining.
        case "bmp":
            return "image/bmp"
        case "ico":
            return "image/x-icon"
        case "avif":
            return "image/avif"
        case "gif":
            return "image/gif"
        case "jpeg", "jpg":
            return "image/jpeg"
        case "png":
            return "image/png"
        case "svg":
            return "image/svg+xml"
        case "webp":
            return "image/webp"
        case "aac":
            return "audio/aac"
        case "m4a":
            return "audio/mp4"
        case "mp3":
            return "audio/mpeg"
        case "oga", "ogg":
            return "audio/ogg"
        case "wav":
            return "audio/wav"
        case "m4v", "mp4":
            return "video/mp4"
        case "mov":
            return "video/quicktime"
        case "ogv":
            return "video/ogg"
        case "webm":
            return "video/webm"
        case "woff":
            return "font/woff"
        case "woff2":
            return "font/woff2"
        case "ttf":
            return "font/ttf"
        case "otf":
            return "font/otf"
        default:
            return "application/octet-stream"
        }
    }

    /// Builds the cache identity for a resource key.
    ///
    /// `baseDirectory` qualifies the identity because the same relative key can name a
    /// different file per directory. Omitting it from a subdirectory lookup would let
    /// one stylesheet's hit or miss decide for another.
    private func resourceCacheKey(for key: String, relativeTo baseDirectory: String? = nil) -> String {
        let normalized = (key.removingPercentEncoding ?? key)
            .components(separatedBy: CharacterSet(charactersIn: "?#"))
            .first?
            .replacingOccurrences(of: "/", with: "\\") ?? key
        guard let baseDirectory, !baseDirectory.isEmpty else { return normalized }
        return "\(baseDirectory)/\(normalized)"
    }

    private func cacheDataURI(_ dataURI: String, for key: String) {
        let bytes = dataURI.utf8.count
        guard bytes <= maxMDictCachedSingleDataURIBytes else { return }

        if let oldValue = cachedDataURIs[key] {
            dataURICacheBytes -= oldValue.utf8.count
        }
        cachedDataURIs[key] = dataURI
        dataURICacheBytes += bytes
        markDataURICacheHit(key)

        while dataURICacheBytes > maxMDictCachedDataURIBytes,
              let evictedKey = dataURICacheOrder.first {
            dataURICacheOrder.removeFirst()
            if let evicted = cachedDataURIs.removeValue(forKey: evictedKey) {
                dataURICacheBytes -= evicted.utf8.count
            }
        }
    }

    private func cacheStylesheet(
        _ css: String,
        for key: String,
        sidecarPath: String? = nil
    ) {
        let bytes = css.utf8.count
        guard bytes <= maxMDictCachedCSSEntryBytes else { return }
        if let oldValue = cachedStylesheets[key] {
            stylesheetCacheBytes -= oldValue.utf8.count
        }
        cachedStylesheets[key] = css
        stylesheetSidecarPaths[key] = sidecarPath
        stylesheetCacheBytes += bytes
        markStylesheetCacheHit(key)

        while stylesheetCacheBytes > maxMDictCachedCSSBytes,
              let evictedKey = stylesheetCacheOrder.first {
            stylesheetCacheOrder.removeFirst()
            if let evicted = cachedStylesheets.removeValue(forKey: evictedKey) {
                stylesheetCacheBytes -= evicted.utf8.count
            }
            stylesheetSidecarPaths.removeValue(forKey: evictedKey)
        }
    }

    private func markDataURICacheHit(_ key: String) {
        dataURICacheOrder.removeAll { $0 == key }
        dataURICacheOrder.append(key)
    }

    private func markStylesheetCacheHit(_ key: String) {
        stylesheetCacheOrder.removeAll { $0 == key }
        stylesheetCacheOrder.append(key)
    }

    private func markMissingResource(_ key: String) {
        guard missingResourceKeys.insert(key).inserted else { return }
        missingResourceOrder.append(key)
        while missingResourceOrder.count > maxMDictMissingResourceCount,
              let evicted = missingResourceOrder.first {
            missingResourceOrder.removeFirst()
            missingResourceKeys.remove(evicted)
        }
    }
}

// MARK: - HTML Link Rewriting

extension MDictDictionary {
    /// Rewrites MDict links so WebKit can render local resources without a scheme handler.
    ///
    /// Takes the records of one entry as a list because per-record work (compact
    /// placeholder expansion) must not leak across record boundaries.
    func resolveLinks(in records: [String]) -> String {
        dataURIBudgetMissCount = 0
        chargedCounts.removeAll(keepingCapacity: true)
        chargedBytes.removeAll(keepingCapacity: true)
        inlinedSidecarPaths.removeAll(keepingCapacity: true)

        var result = records
            .map { expandCompactPlaceholders(in: $0) }
            .joined(separator: "\n")
        result = result.replacingOccurrences(
            of: "entry://",
            with: "mdict-entry://"
        )
        result = replaceScriptLinks(in: result)
        result = replaceStylesheetLinks(in: result)
        result = replaceResourceAttributes(in: result)
        result = replaceSourceSets(in: result)
        result = replaceCSSResources(in: result)
        result = replaceAudioConstructors(in: result)
        result = replaceSoundLinks(in: result)
        if let localStylesheet = localStylesheetText() {
            result = "<style>\(localStylesheet)</style>\(result)"
        }
        return result
    }

    /// Expands `` `n` `` placeholders emitted by `Compact` dictionaries.
    ///
    /// A record is split on placeholder markers, and each text segment is wrapped by the
    /// tag pair of the marker that precedes it. Text before the first marker stays
    /// unwrapped. Placeholders with no matching style entry, and records from
    /// dictionaries that are not compact, are returned unchanged.
    ///
    /// The pending tag pair is scoped to one record. Callers must expand each record
    /// separately: expanding a joined document would let a marker that opens a style in
    /// one record wrap the text of the record appended after it.
    ///
    /// Expansion runs before resource rewriting because a placeholder may wrap markup
    /// that carries a resource attribute; expanding first keeps those attributes
    /// visible to the `src` / `srcset` / `sound://` inlining passes.
    func expandCompactPlaceholders(in html: String) -> String {
        let styleSheet = header.styleSheet
        guard header.isCompact, !styleSheet.isEmpty, html.contains("`") else { return html }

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

    /// Resolves `url(...)` targets inside a stylesheet.
    ///
    /// - Parameter baseDirectory: Directory the stylesheet was loaded from, relative to
    ///   the MDX directory. A stylesheet stored at `css/theme.css` resolves `url(flag.png)`
    ///   against `css/`, not against the MDX root. `nil` means the top-level stylesheet
    ///   or a stylesheet that came from the MDD, which has no sidecar directory.
    func replaceCSSResources(in html: String, baseDirectory: String? = nil) -> String {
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

    fileprivate func replaceSoundLinks(in html: String) -> String {
        replaceMatches(
            in: html,
            regex: Self.soundLinkRegex
        ) { match, source in
            guard let keyRange = Range(match.range(at: 1), in: source) else { return nil }
            return dataURI(for: String(source[keyRange]))
        }
    }

    fileprivate func replaceResourceAttributes(in html: String) -> String {
        replaceMatches(
            in: html,
            regex: Self.resourceAttributeRegex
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

    fileprivate func replaceSourceSets(in html: String) -> String {
        replaceMatches(
            in: html,
            regex: Self.sourceSetRegex
        ) { match, source in
            guard let prefixRange = Range(match.range(at: 1), in: source),
                  let valueRange = Range(match.range(at: 2), in: source),
                  let suffixRange = Range(match.range(at: 3), in: source)
            else { return nil }

            let rewritten = source[valueRange]
                .split(separator: ",")
                .map { candidate -> String in
                    let parts = candidate.split(separator: " ", omittingEmptySubsequences: true)
                    guard let key = parts.first,
                          shouldResolveResource(String(key)),
                          let dataURI = dataURI(for: String(key))
                    else { return String(candidate) }

                    let safeURI = dataURI.replacingOccurrences(of: ",", with: "%2C")
                    let descriptor = parts.dropFirst().joined(separator: " ")
                    return descriptor.isEmpty ? safeURI : "\(safeURI) \(descriptor)"
                }
                .joined(separator: ", ")
            return "\(source[prefixRange])\(rewritten)\(source[suffixRange])"
        }
    }

    fileprivate func replaceStylesheetLinks(in html: String) -> String {
        replaceMatches(
            in: html,
            regex: Self.stylesheetLinkRegex
        ) { match, source in
            guard let keyRange = Range(match.range(at: 1), in: source) else { return nil }
            let key = String(source[keyRange])
            guard shouldResolveResource(key),
                  let css = stylesheetText(for: key)
            else { return nil }

            return "<style>\(css)</style>"
        }
    }

    fileprivate func replaceScriptLinks(in html: String) -> String {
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
                  let script = scriptText(for: key)
            else { return nil }

            let attributes = Self.preservedScriptAttributes(
                "\(source[prefixRange])\(source[suffixRange])"
            )
            return "<script\(attributes) nonce=\"easydict-mdict\">"
                + "\(Self.escapeInlineScript(script))</script>"
        }
    }

    fileprivate func replaceAudioConstructors(in html: String) -> String {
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

    fileprivate func replaceMatches(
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

    fileprivate func shouldResolveResource(_ key: String) -> Bool {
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
