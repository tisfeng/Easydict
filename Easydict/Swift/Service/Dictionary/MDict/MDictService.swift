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
@objc(EZMDictService)
@objcMembers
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

    override func supportedQueryType() -> EZQueryTextType {
        [.dictionary, .sentence]
    }

    override func intelligentQueryTextType() -> EZQueryTextType {
        [.dictionary, .sentence]
    }

    override func supportLanguagesDictionary() -> MMOrderedDictionary {
        let ordered = MMOrderedDictionary()
        for lang in EZLanguageManager.shared().allLanguages {
            ordered.setObject(lang as NSString, forKey: lang as NSString)
        }
        return ordered
    }

    override func configurationListItems() -> Any? {
        MDictConfigurationView()
    }

    // MARK: - Translation

    @nonobjc
    override func translate(
        _ text: String,
        from: Language,
        to: Language
    ) async throws
        -> QueryResult {
        let dicts = await MDictManager.shared.dictionariesForLookup()
        guard !dicts.isEmpty else {
            throw QueryError.error(
                type: .noResult,
                message: NSLocalizedString(
                    "service.mdict.error.no_dictionaries",
                    comment: ""
                )
            )
        }

        guard let htmlString = await Self.lookupHTML(text, in: dicts) else {
            throw QueryError(type: .noResult)
        }

        result?.htmlString = htmlString
        return result ?? QueryResult()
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
        let lightText = NSColor.mm_hexString(from: NSColor.ez_resultTextLight())
        let lightBG = NSColor.mm_hexString(from: NSColor.ez_resultViewBgLight())
        let darkText = NSColor.mm_hexString(from: NSColor.ez_resultTextDark())
        let darkBG = NSColor.mm_hexString(from: NSColor.ez_resultViewBgDark())

        return """
        <style>
        /*
         Shell rules carry an extra element selector so that dictionary stylesheets
         cannot reach them. Two separate problems are handled here:

         1. Specificity. A dictionary may ship bare element selectors, and those land
            on this page's chrome because the entry HTML is inlined unscoped. OALD10
            sets `details[open] { background-color: rgb(250, 222, 215) }` (0,1,1),
            which beat the old `.mdict-section` (0,1,0) and tinted the card pink, plus
            `html { font-size: 16px; line-height: 1.4 }`, which beat the old
            `html, body` (0,0,1) on source order alone. `html:root` (0,1,1) guards the
            root element, `html body` (0,0,2) guards the body and its descendants.
         2. Missing declarations. A property this sheet never sets is unprotected no
            matter how specific the selector is: `height` was absent, so the
            dictionary's `14px` applied and collapsed the card to 14x14. Every
            property a dictionary could plausibly set is therefore declared
            explicitly, even where the value is just `auto`, `0` or `normal`.
         */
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
          /*
           Matches the 14pt body text of the app's own result views instead of the
           dictionary's usual 16px root. Dictionary headwords are sized relatively
           (`<b style="font-size:180%">`, `h1.headword { font-size: 2.125rem }`), so
           a 16px base made them look oversized at the same time as the body text.
           `html:root` also means `rem`-based rules follow this value, which is why
           OALD10's headword drops along with everything else.
           */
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
        html body .mdict-section {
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
        html body .mdict-section + .mdict-section {
          margin-top: 18px;
        }
        html body .mdict-summary {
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
          /* Matches the 13pt Service title bar in EZResultView. */
          font-size: 13px;
          font-weight: 400;
          line-height: normal;
          position: static;
          text-transform: none;
          letter-spacing: normal;
          text-shadow: none;
        }
        html body .mdict-entry {
          padding: 8px;
          color: var(--mdict-text);
          background-color: var(--mdict-bg);
          overflow-wrap: anywhere;
        }
        /* Same specificity reason: `html` lifts these above bare element rules. */
        html body .mdict-entry img,
        html body .mdict-entry svg,
        html body .mdict-entry video {
          max-width: 100%;
          height: auto;
        }
        html body .mdict-entry a[href^="data:audio"],
        html body .mdict-entry a[href^="mdict-sound://"],
        html body .mdict-entry a[href^="sound://"] {
          display: inline-flex !important;
          align-items: center;
          justify-content: center;
          width: 24px !important;
          height: 24px !important;
          line-height: 24px !important;
          vertical-align: middle;
          overflow: hidden;
        }
        html body .mdict-entry [class*="sound" i],
        html body .mdict-entry [class*="audio" i],
        html body .mdict-entry [class*="speaker" i] {
          font-size: 16px;
        }
        html body .mdict-entry a[href^="data:audio"] img,
        html body .mdict-entry a[href^="data:audio"] svg,
        html body .mdict-entry a[href^="mdict-sound://"] img,
        html body .mdict-entry a[href^="mdict-sound://"] svg,
        html body .mdict-entry a[href^="sound://"] img,
        html body .mdict-entry a[href^="sound://"] svg,
        html body .mdict-entry input[type="image"][class*="sound" i],
        html body .mdict-entry input[type="image"][class*="audio" i],
        html body .mdict-entry input[type="image"][class*="speaker" i],
        html body .mdict-entry [class*="sound" i] img,
        html body .mdict-entry [class*="audio" i] img,
        html body .mdict-entry [class*="speaker" i] img,
        html body .mdict-entry [class*="sound" i] svg,
        html body .mdict-entry [class*="audio" i] svg,
        html body .mdict-entry [class*="speaker" i] svg {
          width: 24px !important;
          height: 24px !important;
          max-width: 24px !important;
          max-height: 24px !important;
        }
        html body .mdict-entry a[href^="mdict-entry://"] {
          cursor: pointer;
        }
        /*
         COCA measures the widest `.pos` with jQuery `.width()` on load and freezes
         it as an inline px width (48.83px -> "width: 49px") so that every `RANK`
         column lines up. This app scales the page afterwards via
         `changeWebViewBodyFontSize`, so the enlarged `.pos:after { content: "." }`
         no longer fits and the dot wraps onto its own line, which reads as a stray
         red dot. Releasing the width fixes the wrap, and the em-based `min-width`
         restores the column alignment the dictionary wanted without pinning it to
         a px value that stops matching once the font size changes. `!important` is
         required because the value to beat is an inline style.
         */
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
          html body .mdict-entry img,
          html body .mdict-entry svg,
          html body .mdict-entry video {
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
    ) async
        -> String? {
        var sections: [DictionaryHTMLSection] = []

        for dict in dictionaries {
            if Task.isCancelled { break }
            let definition: String
            do {
                guard let lookupResult = try dict.lookup(text),
                      !lookupResult.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else { continue }
                definition = lookupResult
            } catch {
                logError("MDictService: lookup failed in \(dict.title): \(error)")
                continue
            }

            let content = dict.isHTML ? definition : Self.plainTextToHTML(definition)
            sections.append(DictionaryHTMLSection(title: dict.title, html: content))
            await Task.yield()
        }

        return renderWebViewHTML(word: text, sections: sections)
    }

    private static func renderWebViewHTML(
        word _: String,
        sections: [DictionaryHTMLSection]
    )
        -> String? {
        let visibleSections = sections.filter {
            !$0.html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !visibleSections.isEmpty else { return nil }

        let sectionsHTML = visibleSections.map { section in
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
