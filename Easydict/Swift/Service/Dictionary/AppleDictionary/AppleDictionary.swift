//
//  AppleDictionary.swift
//  Easydict
//
//  Created by tisfeng on 2023/7/29.
//  Copyright © 2023 izual. All rights reserved.
//

import AppKit
import Foundation
import SystemPackage
import UniformTypeIdentifiers

// MARK: - Constants

private let kMaxEmbeddedResourceSize = 8 * 1024 * 1024
/// Icon fonts are a few KB; larger text fonts are left as file URLs to keep query HTML small.
private let kMaxEmbeddedFontSize = 512 * 1024
private let kMaxEmbeddedResourceBytesPerQuery = 16 * 1024 * 1024
private let kLegacyHTMLDirectories = [
    "Dict HTML",
    ".Dict HTML",
    "easydict-apple-dictionary-html",
    ".easydict-apple-dictionary-html.noindex",
]

// MARK: - ResourceEmbeddingState

private struct ResourceEmbeddingState {
    var dataURLs: [URL: String] = [:]
    var embeddedBytes = 0
    var loadingURLs: Set<URL> = []
}

// MARK: - AppleDictionary

/// Query service that wraps Apple's built-in dictionaries.
/// Marked as `@unchecked Sendable` because lookups are dispatched to background queues.
class AppleDictionary: QueryService, @unchecked Sendable {
    // MARK: Lifecycle

    required init() {
        super.init()
        self.appleDictionaries = SystemDictionary.active
    }

    init(dictionaryNames names: [String]) {
        super.init()
        self.appleDictionaryNames = names
    }

    // MARK: Internal

    // MARK: - Singleton

    static let shared = AppleDictionary()

    var appleDictionaryNames: [String] {
        get {
            appleDictionaries.map { $0.name }
        }
        set {
            appleDictionaries = newValue.compactMap { SystemDictionary(named: $0) }
        }
    }

    // MARK: - Override Methods

    override func serviceType() -> ServiceType {
        .appleDictionary
    }

    override func apiKeyRequirement() -> ServiceAPIKeyRequirement {
        .none
    }

    override func supportedQueryType() -> EZQueryTextType {
        [.dictionary, .sentence]
    }

    override func intelligentQueryTextType() -> EZQueryTextType {
        [.dictionary, .sentence]
    }

    override func wordLink(_ queryModel: QueryModel) -> String? {
        let encodedText = self.queryModel.queryText.encode()
        return "dict://\(encodedText)"
    }

    override func name() -> String {
        NSLocalizedString("apple_dictionary", comment: "")
    }

    override func supportLanguagesDictionary() -> MMOrderedDictionary {
        let orderedDict = MMOrderedDictionary()
        let allLanguages = EZLanguageManager.shared().allLanguages
        for language in allLanguages {
            orderedDict.setObject(language as NSString, forKey: language as NSString)
        }
        return orderedDict
    }

    /// Translate text using Apple Dictionary HTML lookup.
    @nonobjc
    override func translate(
        _ text: String,
        from: Language,
        to: Language
    ) async throws
        -> QueryResult {
        let generation = QueryService.queryGeneration ?? updateResultLock.withLock { resultGeneration }
        let dictionaries = appleDictionaries
        try Task.checkCancellation()

        // A lookup may take over a second. Never write partially built content into
        // the reusable service result while a new request can take its place.
        let page = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .default).async {
                self.removeLegacyHTMLDirectories()
                let articles = dictionaries.compactMap { dictionary -> Article? in
                    let entries = self.entries(for: text, in: dictionary, language: from)
                    guard !entries.isEmpty else { return nil }
                    if dictionary.url == nil {
                        logWarn(
                            "Apple dictionary has no resource URL: \(dictionary.name), \(dictionary.identifier ?? "<missing>")"
                        )
                    }
                    return Article(
                        title: dictionary.shortName,
                        contentsURL: dictionary.url?.appendingPathComponent("Contents"),
                        entries: entries
                    )
                }
                continuation.resume(returning: self.render(word: text, articles: articles))
            }
        }

        return try updateResultLock.withLock {
            try Task.checkCancellation()
            guard generation == resultGeneration else { throw CancellationError() }
            guard let page else { throw QueryError(type: .noResult) }
            let output = result ?? QueryResult()
            output.htmlString = page.html
            output.htmlStrings = page.entries.map(\.html)
            let texts = page.entries.map(\.text)
            output.innerTexts = texts
            output.translatedResults = texts
            output.copiedText = texts.joined(separator: "\n\n")
            return output
        }
    }

    @nonobjc
    override func detectText(_ text: String) async throws -> Language {
        dictionaryLanguage(for: text)
    }

    override func detectText(
        _ text: String,
        completionHandler: @escaping (Language, Error?) -> ()
    ) {
        completionHandler(dictionaryLanguage(for: text), nil)
    }

    /// Apple Dictionary does not support OCR.
    @nonobjc
    override func ocr(
        _ image: NSImage,
        from: Language,
        to: Language
    ) async throws
        -> EZOCRResult? {
        _ = image
        _ = from
        _ = to
        throw QueryError.error(type: .unsupportedQueryType, message: "Apple Dictionary does not support OCR")
    }

    // MARK: - Public Methods

    func queryDictionary(forText text: String, language: Language) -> Bool {
        guard let name = SystemDictionary.languageNames.first(where: { $0.language == language })?.name,
              let dictionary = SystemDictionary(named: name) else { return false }
        return !entries(for: text, in: dictionary, language: language).isEmpty
    }

    // MARK: Private

    private var appleDictionaries: [SystemDictionary] = []

    private func dictionaryLanguage(for text: String) -> Language {
        SystemDictionary.languageNames.first { queryDictionary(forText: text, language: $0.language) }?
            .language ?? .auto
    }

    private func entries(
        for word: String,
        in dictionary: SystemDictionary,
        language: Language
    )
        -> [SystemDictionary.Entry] {
        dictionary.entries(for: word).filter {
            !$0.html.isEmpty && isValidHeadword($0.headword, queryWord: word, language: language)
        }
    }
}

// MARK: - HTML rendering

extension AppleDictionary {
    /// Matched entries and their resource root are independent of the system dictionary handle.
    struct Article {
        let title: String
        let contentsURL: URL?
        let entries: [SystemDictionary.Entry]
    }

    func render(word: String, articles: [Article]) -> (html: String, entries: [SystemDictionary.Entry])? {
        let entryStyle = DictionaryHTMLRenderer.entryStyle(
            bodyMargin: 10,
            extraCSS: ".custom-iframe-container{margin-top:0;margin-bottom:0;width:100%;}"
        )
        var state = ResourceEmbeddingState()
        let sections = articles.map { article in
            let body = article.entries.map { entry in
                guard let url = article.contentsURL else { return entry.html }
                return embedDictionaryResources(ofHTML: entry.html, in: url, state: &state)
            }.joined()
            return DictionaryHTMLSection(title: article.title, html: "\(entryStyle)\n\n\(body)")
        }
        guard let page = DictionaryHTMLRenderer.render(word: word, sections: sections) else { return nil }
        return (page.htmlString, articles.flatMap(\.entries))
    }

    private func removeLegacyHTMLDirectories() {
        let fileManager = FileManager.default
        let dictionaryURL = URL(
            fileURLWithPath: ("~/Library/Dictionaries" as NSString).expandingTildeInPath,
            isDirectory: true
        )
        for legacyHTMLDirectory in kLegacyHTMLDirectories {
            let legacyHTMLDirectoryURL = dictionaryURL.appendingPathComponent(
                legacyHTMLDirectory,
                isDirectory: true
            )
            if fileManager.fileExists(atPath: legacyHTMLDirectoryURL.path) {
                do {
                    try fileManager.removeItem(at: legacyHTMLDirectoryURL)
                } catch {
                    logError("remove legacy HTML directory error: \(error)")
                }
            }
        }
    }
}

// MARK: - Path Replacement Methods

extension AppleDictionary {
    // MARK: Private

    /// Embeds dictionary media, styles and small fonts so in-memory HTML does not require file access.
    private func embedDictionaryResources(
        ofHTML html: String,
        in contentsURL: URL,
        state: inout ResourceEmbeddingState,
        relativeTo baseURL: URL? = nil
    )
        -> String {
        let patterns: [(pattern: String, pathGroup: Int, extensions: Set<String>?)] = [
            (#"new\s+Audio\(\s*(?:&quot;|&apos;|["'])(.*?)(?:&quot;|&apos;|["'])\s*\)"#, 1, nil),
            (#"<(?:audio|source|img|video)\b[^>]*?\ssrc\s*=\s*(["'])(.*?)\1"#, 2, nil),
            (#"<link\b[^>]*?\shref\s*=\s*(["'])(.*?)\1"#, 2, nil),
            // Font-face declarations are handled separately with a smaller size limit.
            (
                #"@font-face\s*\{[^}]*\}|\burl\(\s*(&quot;|&apos;|["']?)(.*?)\1\s*\)"#, 2,
                ["png", "jpg", "jpeg", "gif", "svg", "webp", "bmp", "ico", "avif", "css"]
            ),
        ]
        var resolvedHTML = html

        for item in patterns {
            guard let regex = try? NSRegularExpression(
                pattern: item.pattern,
                options: [.caseInsensitive, .dotMatchesLineSeparators]
            ) else {
                continue
            }
            let matches = regex.matches(
                in: resolvedHTML,
                range: NSRange(resolvedHTML.startIndex..., in: resolvedHTML)
            )
            for match in matches.reversed() {
                guard match.range(at: item.pathGroup).location != NSNotFound,
                      let pathRange = Range(match.range(at: item.pathGroup), in: resolvedHTML),
                      let dataURL = resourceDataURL(
                          for: String(resolvedHTML[pathRange]),
                          in: contentsURL,
                          state: &state,
                          relativeTo: baseURL,
                          allowedExtensions: item.extensions
                      )
                else {
                    continue
                }
                resolvedHTML.replaceSubrange(pathRange, with: dataURL)
            }
        }
        return embedFontResources(ofHTML: resolvedHTML, in: contentsURL, state: &state, relativeTo: baseURL)
    }

    /// Resolves font URLs only within inline font-face declarations.
    private func embedFontResources(
        ofHTML html: String,
        in contentsURL: URL,
        state: inout ResourceEmbeddingState,
        relativeTo baseURL: URL? = nil
    )
        -> String {
        guard let fontFaceRegex = try? NSRegularExpression(
                  pattern: #"@font-face\s*\{[^}]*\}"#,
                  options: [.caseInsensitive, .dotMatchesLineSeparators]
              ),
              let urlRegex = try? NSRegularExpression(
                  pattern: #"url\(\s*(?:"([^"]*)"|'([^']*)'|([^\s)]+))\s*\)"#,
                  options: [.caseInsensitive]
              )
        else { return html }

        var resolvedHTML = html
        let fontFaces = fontFaceRegex.matches(in: html, range: NSRange(html.startIndex..., in: html))
        for fontFace in fontFaces.reversed() {
            guard let fontFaceRange = Range(fontFace.range, in: resolvedHTML) else { continue }
            var declaration = String(resolvedHTML[fontFaceRange])
            let urls = urlRegex.matches(in: declaration, range: NSRange(declaration.startIndex..., in: declaration))
            for url in urls.reversed() {
                guard let group = (1 ... 3).first(where: { url.range(at: $0).location != NSNotFound }),
                      let pathRange = Range(url.range(at: group), in: declaration),
                      let dataURL = resourceDataURL(
                          for: String(declaration[pathRange]), in: contentsURL, state: &state,
                          relativeTo: baseURL,
                          allowedExtensions: ["ttf", "otf", "woff", "woff2"],
                          maxFileSize: kMaxEmbeddedFontSize
                      )
                else { continue }
                declaration.replaceSubrange(pathRange, with: dataURL)
            }
            resolvedHTML.replaceSubrange(fontFaceRange, with: declaration)
        }
        return resolvedHTML
    }

    private func resourceDataURL(
        for resourcePath: String,
        in contentsURL: URL,
        state: inout ResourceEmbeddingState,
        relativeTo baseURL: URL? = nil,
        allowedExtensions: Set<String>? = nil,
        maxFileSize: Int = kMaxEmbeddedResourceSize
    )
        -> String? {
        let fragment = resourcePath.firstIndex(of: "#").map {
            String(resourcePath[$0...])
        } ?? ""
        let fragmentIndex = resourcePath.firstIndex(of: "#") ?? resourcePath.endIndex
        let pathWithoutFragment = resourcePath[..<fragmentIndex]
        let queryIndex = pathWithoutFragment.firstIndex(of: "?") ?? pathWithoutFragment.endIndex
        let escapedPath = String(pathWithoutFragment[..<queryIndex]).unescapedXMLString().trim()
        let decodedPath = escapedPath.removingPercentEncoding ?? escapedPath
        guard !decodedPath.isEmpty,
              let resourceURL = localResourceURL(for: decodedPath, in: contentsURL, relativeTo: baseURL),
              allowedExtensions?.contains(resourceURL.pathExtension.lowercased()) != false
        else {
            return nil
        }

        // Check the size before the cache so a caller's smaller limit also applies to cached data.
        guard let resourceValues = try? resourceURL.resourceValues(
                  forKeys: [.fileSizeKey, .isRegularFileKey]
              ),
              resourceValues.isRegularFile == true,
              let fileSize = resourceValues.fileSize,
              fileSize <= maxFileSize
        else {
            return nil
        }

        if let dataURL = state.dataURLs[resourceURL] {
            guard state.embeddedBytes + dataURL.utf8.count <= kMaxEmbeddedResourceBytesPerQuery else {
                return nil
            }
            state.embeddedBytes += dataURL.utf8.count
            return dataURL + fragment
        }

        let rootURL = contentsURL.standardizedFileURL.resolvingSymlinksInPath()
        let rootPath = FilePath(rootURL.path).lexicallyNormalized()
        let resolvedPath = FilePath(resourceURL.path).lexicallyNormalized()
        guard resolvedPath.starts(with: rootPath),
              resolvedPath != rootPath,
              var resourceData = FileManager.default.contents(atPath: resolvedPath.string)
        else {
            return nil
        }

        guard !state.loadingURLs.contains(resourceURL), state.loadingURLs.count < 8 else {
            return nil
        }
        var stylesheetState: ResourceEmbeddingState?
        if resourceURL.pathExtension.lowercased() == "css" {
            guard let css = String(data: resourceData, encoding: .utf8) else { return nil }
            // Resolve children provisionally; only the final stylesheet consumes the outer budget.
            var provisionalState = state
            provisionalState.loadingURLs.insert(resourceURL)
            let resolvedCSS = embedDictionaryResources(
                ofHTML: css, in: contentsURL, state: &provisionalState,
                relativeTo: resourceURL.deletingLastPathComponent()
            )
            resourceData = Data(resolvedCSS.utf8)
            stylesheetState = provisionalState
        }

        let mimeType = UTType(filenameExtension: resourceURL.pathExtension)?.preferredMIMEType
            ?? "application/octet-stream"
        let dataURL = "data:\(mimeType);base64,\(resourceData.base64EncodedString())"
        guard state.embeddedBytes + dataURL.utf8.count <= kMaxEmbeddedResourceBytesPerQuery else {
            return nil
        }
        if let stylesheetState {
            state.dataURLs = stylesheetState.dataURLs
        }
        state.dataURLs[resourceURL] = dataURL
        state.embeddedBytes += dataURL.utf8.count
        return dataURL + fragment
    }

    private func localResourceURL(
        for resourcePath: String,
        in contentsURL: URL,
        relativeTo baseURL: URL?
    )
        -> URL? {
        guard !resourcePath.hasPrefix("//"),
              URL(string: resourcePath)?.scheme == nil
        else {
            return nil
        }

        let rootURL = contentsURL.standardizedFileURL.resolvingSymlinksInPath()
        let rootPath = FilePath(rootURL.path).lexicallyNormalized()
        let candidates: [URL]
        if resourcePath.hasPrefix("/") {
            // Dictionary entries may provide absolute paths within their bundle.
            candidates = [URL(fileURLWithPath: resourcePath)]
        } else if let baseURL {
            candidates = [baseURL.appendingPathComponent(resourcePath)]
        } else {
            candidates = [
                rootURL.appendingPathComponent("Resources", isDirectory: true)
                    .appendingPathComponent(resourcePath),
                rootURL.appendingPathComponent(resourcePath),
            ]
        }
        for candidate in candidates {
            let resourceURL = candidate
                .standardizedFileURL
                .resolvingSymlinksInPath()
            let resolvedPath = FilePath(resourceURL.path).lexicallyNormalized()
            if resolvedPath.starts(with: rootPath),
               resolvedPath != rootPath,
               (try? resourceURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                return resourceURL
            }
        }
        return nil
    }
}

// MARK: - Headword Validation

extension AppleDictionary {
    // MARK: Private

    private func isValidHeadword(_ headword: String, queryWord word: String, language: Language?)
        -> Bool {
        // Convert to case-insensitive and accent-insensitive normalized string
        let normalizedWord = word.foldedString()
        let normalizedHeadword = headword.foldedString()

        // Filter results like "-log", "log-" when querying "log"
        let remainedText = normalizedHeadword.replacingOccurrences(of: normalizedWord, with: "")
        if remainedText == "-" {
            return false
        }

        // If text is Chinese
        if let language, EZLanguageManager.shared().isChineseLanguage(language) {
            if word.count == 1 {
                return true
            }

            let simplifiedWord = normalizedWord.toSimplifiedChinese()
            let simplifiedHeadword = normalizedHeadword.toSimplifiedChinese()

            let pureChineseHeadwords = simplifiedHeadword.removingAlphabet().trim()
            let hasWordSubstring = pureChineseHeadwords.contains(simplifiedWord)
            return hasWordSubstring
        }

        // If text is not Chinese
        let isQueryDictionary: Bool
        if let language {
            isQueryDictionary = word.shouldQueryDictionary(withLanguage: language, maxWordCount: 1)
        } else {
            isQueryDictionary = false
        }

        if isQueryDictionary {
            // LaTeX == latex
            if normalizedWord.caseInsensitiveCompare(normalizedHeadword) == .orderedSame {
                return true
            }

            // Filter cases like queryViewController --> query
            if word.isEnglishWordWithMaxLength(30) {
                let splitWord = word.splitCodeText().lowercased()
                let splitHeadword = headword.splitCodeText().lowercased()

                if splitWord.wordCount != splitHeadword.wordCount,
                   splitWord.contains(splitHeadword) {
                    return false
                }
            }
            return true
        } else {
            if normalizedHeadword.contains(normalizedWord) {
                return true
            }
        }

        return false
    }
}
