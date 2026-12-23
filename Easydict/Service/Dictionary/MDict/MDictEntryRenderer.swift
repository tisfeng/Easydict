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
        var result = MDictMarkup.rewrite(html) { element in
            let tag = element.name
            guard !element.closing, !element.attributes.isEmpty || element.body != nil else { return nil }
            let raw = String(element.attributes)
            if let content = element.body {
                guard tag == "script" || tag == "style" else { return nil }
                let body = String(content)
                if tag == "script", let src = Self.attribute("src", in: raw) {
                    guard body.trimmedForMDict.isEmpty, shouldResolveResource(src),
                          let script = resources.scriptText(for: src, limit: budget.textLimit),
                          budget.reserveText(script) else { return nil }
                    let kept = replaceMatches(in: raw, regex: Self.attributeRegex) { item, text in
                        guard let key = Range(item.range(at: 1), in: text) else { return nil }
                        return ["src", "nonce"].contains(text[key].lowercased()) ? "" : nil
                    }.trimmedForMDict
                    let attrs = kept.isEmpty ? "" : " " + kept
                    return "<script\(attrs) nonce=\"easydict-mdict\">"
                        + Self.escapeInlineScript(rewriteScript(script)) + "</script>"
                }
                let updated = tag == "style" ? replaceCSSResources(in: body) : rewriteScript(body)
                return updated == body ? nil : element.replacingBody(with: updated)
            }
            if tag == "link", Self.attribute("rel", in: raw)?.lowercased() == "stylesheet",
               let href = Self.attribute("href", in: raw), shouldResolveResource(href) {
                // Unresolved local stylesheets can block WebKit's initial layout and hide the entire entry.
                guard let sheet = resources.stylesheet(for: href, limit: budget.textLimit),
                      budget.reserveText(sheet.text) else { return "" }
                if sheet.isBaseFile { didInlineBaseStylesheet = true }
                let css = replaceCSSResources(in: sheet.text, baseDirectory: sheet.directory)
                let media = Self.attribute("media", in: raw)
                    .map { " media=\"\($0.replacingOccurrences(of: "\"", with: "&quot;"))\"" } ?? ""
                return "<style\(media)>\(css)</style>"
            }
            let rewritten = rewriteAttributes(raw, media: Self.mediaElements.contains(tag))
            guard rewritten != raw else { return nil }
            return element.replacingAttributes(with: rewritten)
        }
        if !didInlineBaseStylesheet, let css = resources.baseStylesheet(limit: budget.textLimit),
           budget.reserveText(css) {
            result = "<style>\(replaceCSSResources(in: css))</style>\(result)"
        }
        return result
    }

    // MARK: Private

    private static let attributeRegex = makeRegex(#"(?is)\s+([\w:-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>]+))"#)
    private static let mediaElements: Set<String> = ["img", "source", "audio", "video", "track", "input", "embed"]
    // A single pass gives earlier references priority when mixed forms compete for media bytes.
    private static let scriptResourceRegex = makeRegex(
        #"(?:(?:\.\s*|(?<![\w$-]))(?:src|poster)\s*=\s*|(?i:\bnew\s+Audio\(\s*))"# +
            #"(["']|&quot;)(.*?)\1|(?i:(?<![A-Za-z0-9_-])(?:mdict-sound|sound)://([^"'\s)<>]+))"#
    )
    private static let cssURLRegex = makeRegex(#"(?i)(url\(\s*["']?)([^"')]+?)(["']?\s*\))"#)
    private static let compactPlaceholderRegex = makeRegex("`(\\d+)`")

    private let resources: MDictResources
    private let styleSheet: [String: MDictStyleTagPair]
    private var budget: MDictResourceBudget
    private var didInlineBaseStylesheet = false

    private static func valueRange(_ match: NSTextCheckingResult, in text: String) -> Range<String.Index>? {
        for i in 2 ... 4 where match.range(at: i).location != NSNotFound {
            return Range(match.range(at: i), in: text)
        }
        return nil
    }

    private static func attribute(_ name: String, in text: String) -> String? {
        for match in attributeRegex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let key = Range(match.range(at: 1), in: text), text[key].lowercased() == name,
                  let value = valueRange(match, in: text) else { continue }
            return String(text[value])
        }
        return nil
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

    private func rewriteAttributes(_ raw: String, media: Bool) -> String {
        replaceMatches(in: raw, regex: Self.attributeRegex) { match, tag in
            guard let full = Range(match.range, in: tag),
                  let key = Range(match.range(at: 1), in: tag),
                  let value = Self.valueRange(match, in: tag) else { return nil }
            let name = tag[key].lowercased()
            let original = String(tag[value])
            let lower = original.prefix(32).lowercased()
            let replacement: String
            if name.hasPrefix("on") || (name == "href" && lower.trimmedForMDict.hasPrefix("javascript:")) {
                replacement = rewriteScript(original)
            } else if name == "style" {
                replacement = replaceCSSResources(in: original)
            } else if name == "href", lower.hasPrefix("entry://") {
                replacement = "mdict-entry://" + original.dropFirst("entry://".count)
            } else if lower.hasPrefix("sound://") || lower.hasPrefix("mdict-sound://") {
                replacement = rewriteScript(original)
            } else if name == "data-srcset" || (media && name == "srcset") {
                replacement = replaceSourceSets(in: original)
            } else {
                guard name == "data-src" || name == "data-poster" || (media && ["src", "poster"].contains(name)),
                      shouldResolveResource(original), let uri = dataURI(for: original) else { return nil }
                replacement = uri
            }
            guard original != replacement else { return nil }
            let quoted = match.range(at: 4).location == NSNotFound ? replacement : "\"\(replacement)\""
            return String(tag[full.lowerBound ..< value.lowerBound]) + quoted +
                tag[value.upperBound ..< full.upperBound]
        }
    }

    private func rewriteScript(_ script: String) -> String {
        replaceMatches(in: script, regex: Self.scriptResourceRegex) { match, text in
            if let sound = Range(match.range(at: 3), in: text) {
                return dataURI(for: String(text[sound]))
            }
            guard let full = Range(match.range, in: text),
                  let key = Range(match.range(at: 2), in: text) else { return nil }
            var path = String(text[key])
            if let scheme = path.range(of: #"^(?:mdict-)?sound://"#, options: [.regularExpression, .caseInsensitive]) {
                path.removeSubrange(scheme)
            }
            guard let uri = dataURI(for: path) else { return nil }
            return String(text[full.lowerBound ..< key.lowerBound]) + uri + text[key.upperBound ..< full.upperBound]
        }
    }

    private func dataURI(for key: String, relativeTo directory: String? = nil) -> String? {
        guard shouldResolveResource(key) else { return nil }
        return resources.dataURI(for: key, relativeTo: directory, budget: &budget)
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
            guard let dataURI = dataURI(for: key, relativeTo: baseDirectory)
            else { return nil }

            return "\(source[prefixRange])\(dataURI)\(source[suffixRange])"
        }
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

    private func replaceMatches(
        in html: String,
        regex: NSRegularExpression,
        replacement: (NSTextCheckingResult, String) -> String?
    )
        -> String {
        var result = ""
        var cursor = html.startIndex
        for match in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let range = Range(match.range, in: html),
                  let value = replacement(match, html) else { continue }
            result += html[cursor ..< range.lowerBound]
            result += value
            cursor = range.upperBound
        }
        if cursor == html.startIndex { return html }
        result += html[cursor...]
        return result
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
