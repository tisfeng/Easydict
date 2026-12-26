//
//  MDictService.swift
//  Easydict
//
//  Created by Kuroda Kayn on 2026/05/01.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Foundation

// MARK: - MDictService

/// Query service that looks up words in user-imported MDict (MDX/MDD) dictionaries.
///
/// Renders a dedicated MDict result page in the WebView. Dictionary entries are
/// embedded directly in collapsible sections so WebKit can apply appearance,
/// sizing, and link handling without iframe compensation logic.
class MDictService: QueryService, @unchecked Sendable {
    // MARK: Internal

    // MARK: - QueryService overrides

    override func serviceType() -> ServiceType {
        .mDict
    }

    override func name() -> String {
        NSLocalizedString("service.mdict.name", comment: "")
    }

    override func apiKeyRequirement() -> ServiceAPIKeyRequirement {
        .none
    }

    override func supportedQueryType() -> QueryTextType {
        [.dictionary, .sentence]
    }

    override func intelligentQueryTextType() -> QueryTextType {
        [.dictionary, .sentence]
    }

    override func configurationListItems() -> Any? {
        MDictConfigurationView()
    }

    // MARK: - Translation

    override func translate(
        _ text: String,
        from: TranslationLanguage,
        to: TranslationLanguage
    ) async throws
        -> QueryResult {
        let generation = QueryService.queryGeneration ?? updateResultLock.withLock { resultGeneration }
        let dicts = await MDictManager.shared.dictionariesForLookup()
        try Task.checkCancellation()
        guard !dicts.isEmpty else {
            throw QueryError.error(
                type: .noResult,
                message: NSLocalizedString(
                    "service.mdict.error.no_dictionaries",
                    comment: ""
                )
            )
        }

        let html = try await Self.lookupHTML(text, in: dicts)
        // A dictionary may have been removed or its file access revoked during lookup.
        let current = await MDictManager.shared.enabledDictionaries
        return try updateResultLock.withLock {
            try Task.checkCancellation()
            guard generation == resultGeneration else { throw CancellationError() }
            guard dicts.elementsEqual(current, by: { $0 === $1 }) else { throw QueryError(type: .noResult) }
            guard let html else { throw QueryError(type: .noResult) }
            let output = result ?? QueryResult()
            output.htmlString = html
            return output
        }
    }

    /// Shared geometry for the query page and scoped Anki fields.
    static func sectionStyle(root: String) -> String {
        """
        \(root) .mdict-section {
          display: block;
          width: auto;
          height: auto;
          margin: 8px 6px 16px;
          padding: 0;
          border: 1px solid var(--mdict-border);
          border-radius: 7px;
          overflow: hidden;
          position: static;
          background-color: var(--mdict-bg);
          background-image: none;
        }
        \(root) .mdict-section + .mdict-section {
          margin-top: 18px;
        }
        \(root) .mdict-summary {
          display: block;
          width: auto;
          height: auto;
          margin: 0;
          padding: 7px 10px;
          border: 0;
          border-bottom: 1px solid var(--mdict-border);
          color: var(--mdict-text);
          background-color: var(--mdict-summary-bg);
          background-image: none;
          text-align: center;
          font-size: 13px;
          font-weight: 400;
          line-height: normal;
          position: static;
          text-transform: none;
          letter-spacing: normal;
          text-shadow: none;
        }
        \(root) .mdict-entry {
          padding: 8px;
          color: var(--mdict-text);
          background-color: var(--mdict-bg);
          overflow-wrap: anywhere;
        }
        """
    }

    // MARK: Private

    private static let scriptNames = [
        "darkreader.min",
        "MDictStyleScript",
        "MDictEntryScript",
    ]

    private static var contentSecurityPolicy: String {
        """
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; \
        img-src data: blob:; media-src data: blob:; font-src data:; \
        style-src 'unsafe-inline'; script-src 'unsafe-inline';">
        """
    }

    private static var webViewStyle: String {
        let lightText = QueryColors.light.textHex
        let lightBG = QueryColors.light.resultHex
        let darkText = QueryColors.dark.textHex
        let darkBG = QueryColors.dark.resultHex

        return """
        <style>
        /* Entries share a document. Guard the shell against common global rules such as
           OALD10's details[open] background and fixed dimensions. */
        :root {
          color-scheme: light dark;
          --mdict-text: \(lightText);
          --mdict-bg: \(lightBG);
          --mdict-border: #D8D8D8;
          --mdict-summary-bg: rgba(0, 0, 0, 0.03);
        }
        html:root,
        html body {
          margin: 0;
          padding: 0;
          color: var(--mdict-text);
          background-color: var(--mdict-bg);
          font-family: system-ui;
          font-size: 14px;
          line-height: normal;
        }
        @media (prefers-color-scheme: dark) {
          :root {
            --mdict-text: \(darkText);
            --mdict-bg: \(darkBG);
            --mdict-border: #707173;
            --mdict-summary-bg: rgba(255, 255, 255, 0.04);
          }
        }
        \(sectionStyle(root: "html body"))
        html body .mdict-entry :is(img, svg, video) {
          max-width: 100%;
          height: auto;
        }
        /* Text links must grow with their labels. Only icons have fixed dimensions. */
        html body .mdict-entry a:is([href^="data:audio"], [href^="mdict-sound://"], [href^="sound://"]) {
          display: inline-flex;
          align-items: center;
          justify-content: center;
          min-width: 24px;
          min-height: 24px;
          vertical-align: middle;
        }
        html body .mdict-entry :is([class*="sound" i], [class*="audio" i], [class*="speaker" i]) {
          font-size: 16px;
        }
        html body .mdict-entry a:is([href^="data:audio"], [href^="mdict-sound://"], [href^="sound://"]) :is(img, svg),
        html body .mdict-entry input[type="image"]:is([class*="sound" i], [class*="audio" i], [class*="speaker" i]),
        html body .mdict-entry :is([class*="sound" i], [class*="audio" i], [class*="speaker" i]) :is(img, svg) {
          width: 24px !important;
          height: 24px !important;
          max-width: 24px !important;
          max-height: 24px !important;
        }
        html body .mdict-entry a[href^="mdict-entry://"] {
          cursor: pointer;
        }
        /* COCA pins the measured width in pixels before the app scales the text. */
        html body .mdict-entry .coca .pos {
          width: auto !important;
          min-width: 3em;
        }
        @media (prefers-color-scheme: dark) {
          html:root,
          html body,
          html body .mdict-entry {
            color: \(darkText);
            background-color: \(darkBG) !important;
            filter: none !important;
          }
          html body .mdict-entry :is(img, svg, video) {
            filter: none !important;
          }
        }
        </style>
        """
    }

    private static var pageScripts: String {
        scriptNames
            .map { Self.scriptHTML(named: $0) }
            .joined(separator: "\n")
    }

    private static func scriptHTML(named scriptName: String) -> String {
        guard let script = scriptText(named: scriptName) else {
            assertionFailure("Missing MDict script resource: \(scriptName)")
            return ""
        }
        return """
        <script>
        \(script)
        </script>
        """
    }

    private static func scriptText(named scriptName: String) -> String? {
        guard let url = Bundle.main.url(forResource: scriptName, withExtension: "js") else {
            return nil
        }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    private static func lookupHTML(
        _ text: String,
        in dictionaries: [MDictDictionary]
    ) async throws
        -> String? {
        // Large collections may match the same term in many books. Keep later definitions
        // readable even when earlier sections exhaust the page's inline resource allowance.
        var remaining = 32 * 1024 * 1024
        var sections: [DictionaryHTMLSection] = []

        for dict in dictionaries {
            try Task.checkCancellation()
            let definition: String
            do {
                guard let lookupResult = try dict.lookup(text, resourceLimit: remaining),
                      !lookupResult.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else { continue }
                definition = lookupResult
            } catch {
                logError("MDictService: lookup failed in \(dict.title): \(error)")
                continue
            }

            let content = dict.isHTML ? definition : Self.plainTextToHTML(definition)
            remaining = max(0, remaining - content.utf8.count)
            sections.append(DictionaryHTMLSection(title: dict.title, html: content))
            await Task.yield()
        }

        try Task.checkCancellation()
        return renderWebViewHTML(sections: sections)
    }

    private static func renderWebViewHTML(sections: [DictionaryHTMLSection]) -> String? {
        guard !sections.isEmpty else { return nil }
        let sectionsHTML = sections.map { section in
            let title = section.title.escapedXMLString()
            return """
            <details class="mdict-section" open>\
            <summary class="mdict-summary">\(title)</summary>\
            <div class="mdict-entry">\(section.html)</div>\
            </details>
            """
        }.joined(separator: "\n")

        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="UTF-8">
        <meta name="color-scheme" content="light dark">
        \(contentSecurityPolicy)
        \(webViewStyle)
        \(pageScripts)
        </head>
        <body>
        \(sectionsHTML)
        </body>
        </html>
        """
    }

    private static func plainTextToHTML(_ text: String) -> String {
        let escaped = text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        let paragraphs = escaped
            .components(separatedBy: "\n\n")
            .map { "<p>\($0.replacingOccurrences(of: "\n", with: "<br>"))</p>" }
            .joined()
        return "<div>\(paragraphs)</div>"
    }
}
