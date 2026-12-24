//
//  MDictEntryRenderer.swift
//  Easydict
//
//  Created by Kuroda Kayn on 2026/05/01.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - MDictEntryRenderer

/// State that must never carry over from one lookup to the next.
final class MDictEntryRenderer {
    // MARK: Lifecycle

    init(resources: MDictResources, styleSheet: [String: MDictStyleTagPair], resourceLimit: Int) {
        self.budget = MDictResourceBudget(limit: resourceLimit)
        self.resources = resources
        self.styleSheet = styleSheet
    }

    // MARK: Internal

    func resolveLinks(in records: [String]) -> String {
        let html = records.map { expandCompactPlaceholders(in: $0) }.joined(separator: "\n")
        let result = MDictMarkup.rewrite(html, transform: render)
        guard !didInlineBaseStylesheet, let css = resources.baseStylesheet(limit: budget.textLimit),
              budget.reserveText(css) else { return result }
        return "<style>\(rewriteCSS(css))</style>\(result)"
    }

    // MARK: Private

    private static let mediaElements: Set<String> = ["img", "source", "audio", "video", "track", "input", "embed"]

    private let resources: MDictResources
    private let styleSheet: [String: MDictStyleTagPair]
    private var budget: MDictResourceBudget
    private var didInlineBaseStylesheet = false

    private func render(_ element: MDictMarkup.Element) -> String? {
        guard !element.closing else { return nil }
        if let body = element.body {
            switch element.name {
            case "script": return renderScript(element, body: String(body))
            case "style": return element.replacingBody(with: rewriteCSS(String(body)))
            default: return nil
            }
        }
        guard !element.attributes.isEmpty else { return nil }
        if element.isActiveStylesheet, let href = element["href"], shouldResolveResource(href) {
            return renderStylesheet(href, media: element["media"])
        }
        let media = Self.mediaElements.contains(element.name)
        return element.rewritingAttributes { name, value in
            rewriteAttribute(name, value: value, media: media)
        }
    }

    private func renderStylesheet(_ href: String, media: String?) -> String {
        // An unresolved local stylesheet can block WebKit's initial layout.
        guard let sheet = resources.stylesheet(for: href, limit: budget.textLimit),
              budget.reserveText(sheet.text) else { return "" }
        if sheet.isBaseFile { didInlineBaseStylesheet = true }
        let attributes = media.map { " media=\"\($0.replacingOccurrences(of: "\"", with: "&quot;"))\"" } ?? ""
        return "<style\(attributes)>\(rewriteCSS(sheet.text, directory: sheet.directory))</style>"
    }

    private func renderScript(_ element: MDictMarkup.Element, body: String) -> String? {
        guard let src = element["src"] else { return element.replacingBody(with: rewriteScript(body)) }
        guard body.trimmedForMDict.isEmpty, shouldResolveResource(src),
              let script = resources.scriptText(for: src, limit: budget.textLimit),
              budget.reserveText(script) else { return nil }
        let kept = element.inlineScriptAttributes
        let attrs = kept.isEmpty ? "" : " " + kept
        let code = rewriteScript(script).replacingOccurrences(
            of: "</script",
            with: "<\\/script",
            options: .caseInsensitive
        )
        return "<script\(attrs) nonce=\"easydict-mdict\">\(code)</script>"
    }

    private func rewriteAttribute(_ name: String, value: String, media: Bool) -> String? {
        let lower = value.prefix(32).lowercased()
        if name.hasPrefix("on") || (name == "href" && lower.trimmedForMDict.hasPrefix("javascript:")) {
            return rewriteScript(value)
        }
        if name == "style" { return rewriteCSS(value) }
        if name == "href", lower.hasPrefix("entry://") {
            return "mdict-entry://" + value.dropFirst("entry://".count)
        }
        if lower.hasPrefix("sound://") || lower.hasPrefix("mdict-sound://") { return rewriteSound(value) }
        if name == "data-srcset" || (media && name == "srcset") { return replaceSourceSets(in: value) }
        guard name == "data-src" || name == "data-poster" || (media && ["src", "poster"].contains(name))
        else { return nil }
        return dataURI(for: value)
    }

    /// Visit literal bindings in source order so all forms share the same resource allowance.
    private func rewriteScript(_ script: String) -> String {
        let bindings = #/
            //[^\r\n]* | /\*(?:[^*]|\*(?!/))*\*/ |
            (?:
                (?:
                    (\b(?:src|poster)\s*=|(?i:\bnew\s+Audio\s*\()) |
                    (\bstyle(?:\s*\.\s*\w+)?\s*= |
                     \bsetAttribute\(\s*["']style["']\s*, |
                     \bstyle\.setProperty\(\s*["'][^"']+["']\s*,)
                ) \s*
            )?
            (?:"((?:\\.|[^"\\])*)"|'((?:\\.|[^'\\])*)'|&quot;(.*?)&quot;|`((?:\\.|[^`\\])*)`)
        /#
        return script.replacing(bindings.wordBoundaryKind(.simple)) { match -> String in
            guard let value = match.3 ?? match.4 ?? match.5 ?? match.6 else { return String(match.0) }
            let text = String(value)
            let replacement: String
            if match.2 != nil {
                replacement = rewriteCSS(text)
            } else if match.1 != nil {
                let prefix = text.prefixMatch(of: #/(?i)(?:mdict-)?sound:///#)
                let path = prefix.map { String(text[$0.range.upperBound...]) } ?? text
                replacement = dataURI(for: path) ?? text
            } else {
                replacement = rewriteSound(text)
            }
            return match.0[..<value.startIndex] + replacement + match.0[value.endIndex...]
        }
    }

    private func rewriteSound(_ text: String) -> String {
        text.replacing(#/(?i)\b(?:mdict-)?sound://([^"'\s)<>]+)/#) { match in
            dataURI(for: String(match.1)) ?? String(match.0)
        }
    }

    private func rewriteCSS(_ css: String, directory: String? = nil) -> String {
        let urls = #/(?i)\burl\(\s*(?:"([^"]+)"|'([^']+)'|([^"')]+?))\s*\)/#
        return css.replacing(urls.wordBoundaryKind(.simple)) { match -> String in
            guard let key = match.1 ?? match.2 ?? match.3,
                  let uri = dataURI(for: String(key), relativeTo: directory) else { return String(match.0) }
            return match.0[..<key.startIndex] + uri + match.0[key.endIndex...]
        }
    }

    private func dataURI(for key: String, relativeTo directory: String? = nil) -> String? {
        guard shouldResolveResource(key) else { return nil }
        return resources.dataURI(for: key, relativeTo: directory, budget: &budget)
    }

    /// Expand each record separately so a pending tag cannot wrap the next record.
    private func expandCompactPlaceholders(in html: String) -> String {
        guard !styleSheet.isEmpty, html.contains("`") else { return html }

        var result = ""
        var cursor = html.startIndex
        var pendingPair: MDictStyleTagPair?
        for marker in html.matches(of: #/`(\d+)`/#) {
            guard let pair = styleSheet[String(marker.1)] else { continue }
            let segment = html[cursor ..< marker.range.lowerBound]
            result += pendingPair.map { $0.open + segment + $0.close } ?? segment
            pendingPair = pair
            cursor = marker.range.upperBound
        }
        let tail = html[cursor...]
        result += pendingPair.map { $0.open + tail + $0.close } ?? tail
        return result
    }

    private func replaceSourceSets(in html: String) -> String {
        var remaining = html[...]
        var rewritten = ""
        while !remaining.isEmpty {
            let separators = remaining.prefix { $0.isWhitespace || $0 == "," }
            rewritten += separators
            remaining = remaining.dropFirst(separators.count)

            // A data URL contains a comma between its metadata and payload.
            let isData = remaining.prefix(5).lowercased() == "data:"
            let token = remaining.prefix { !$0.isWhitespace && (isData || $0 != ",") }
            let key = String(token)
            rewritten += dataURI(for: key) ?? key
            remaining = remaining.dropFirst(token.count)
            if token.last != "," {
                let descriptors = remaining.prefix { $0 != "," }
                rewritten += descriptors
                remaining = remaining.dropFirst(descriptors.count)
            }
        }
        return rewritten
    }

    private func shouldResolveResource(_ key: String) -> Bool {
        let lowercased = key.prefix(16).lowercased()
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

extension String {
    fileprivate var trimmedForMDict: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
