//
//  MDictAnkiExporter.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/26.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - MDictAnkiExporter

/// Rebuild a passive fragment. Never copy source tags, navigation, scripts or media into a note.
enum MDictAnkiExporter {
    // MARK: Internal

    static func fragment(_ html: String) -> String {
        var stack: [String] = []
        var sheets: [String] = []
        var book = 0
        var budget = 256 * 1024
        var scope = ""
        var seen = Set<String>()
        let body = MDictMarkup.export(html) { element in
            let name = element.name
            if name == "style", let css = element.body, !scope.isEmpty {
                let media = element["media"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                guard ["", "all", "screen"].contains(media), budget > 0 else { return nil }
                // The query renderer has expanded local resources to data URIs. Do not charge
                // embedded fonts or images against the card's presentation budget.
                let sheet = CardCSS.removingResources(String(css))
                guard sheet.utf8.count <= budget, seen.insert(sheet).inserted else { return nil }
                let rules = CardCSS(scope: scope).rules(sheet)
                guard rules.utf8.count <= budget else { return nil }
                budget -= max(sheet.utf8.count, rules.utf8.count)
                if !rules.isEmpty { sheets.append(rules) }
                return nil
            }
            guard tags.contains(name) else { return nil }
            if element.closing {
                guard let index = stack.lastIndex(of: name) else { return nil }
                let end = stack[index...].reversed().map { "</\($0)>" }.joined()
                stack.removeSubrange(index...)
                if stack.isEmpty { scope = "" }
                return end
            }
            var classes = (element["class"] ?? "").split(whereSeparator: \.isWhitespace)
                .filter { $0.wholeMatch(of: #/[a-zA-Z0-9_-]+/#) != nil && !$0.hasPrefix("ez-md-") }
                .map(String.init)
            if stack.isEmpty, name == "details", classes.contains("mdict-section") {
                book += 1
                scope = "ez-md-\(book)"
                classes.append(scope)
                seen.removeAll()
            }
            var attrs = name == "details" ? " open" : ""
            if !scope.isEmpty {
                if !classes.isEmpty { attrs += " class=\"\(classes.joined(separator: " "))\"" }
                if let id = element["id"], id.wholeMatch(of: #/[a-zA-Z0-9_-]+/#) != nil {
                    attrs += " id=\"\(scope)-\(id)\""
                }
                if let raw = element["style"], budget > 0 {
                    let style = CardCSS.removingResources(raw)
                    if style.utf8.count <= budget {
                        budget -= style.utf8.count
                        let safe = CardCSS.declarations(style)
                        if !safe.isEmpty { attrs += " style=\"\(safe.escapedXMLString())\"" }
                    }
                }
            }
            if name != "hr", name != "br" { stack.append(name) }
            return "<\(name)\(attrs)>"
        }.trimmingCharacters(in: .whitespacesAndNewlines) + stack.reversed().map { "</\($0)>" }.joined()
        guard book > 0 else { return body }
        return "<style>\(shell)\(sheets.joined())</style><div class=\"ez-md-card\">\(body)</div>"
    }

    // MARK: Private

    private static let tags: Set<String> = [
        "details", "summary", "div", "span", "p", "br", "hr", "em", "strong", "i", "b", "u", "s", "small", "sup", "sub",
        "ol", "ul", "li", "dl", "dt", "dd", "h1", "h2", "h3", "h4", "h5", "h6", "blockquote", "pre",
        "code", "table", "thead", "tbody", "tr", "th", "td", "ruby", "rt", "rp",
    ]

    // Dictionary colors often assume a light background. Invert the entire opaque entry
    // in night mode, keeping the original text/background contrast without running Dark Reader.
    private static let nightStyle = """
    --mdict-text:\(QueryColors.dark.textHex);--mdict-bg:\(QueryColors.dark.resultHex);
    --mdict-border:#707173;--mdict-summary-bg:rgba(255,255,255,.04);
    --mdict-filter:invert(1) hue-rotate(180deg);
    """

    private static let shell = """
    .ez-md-card{font:14px system-ui;text-align:left;--mdict-text:\(QueryColors.light.textHex);
    --mdict-bg:\(QueryColors.light.resultHex);--mdict-border:#D8D8D8;--mdict-summary-bg:rgba(0,0,0,.03)}
    .nightMode .ez-md-card { \(nightStyle) }
    @media (prefers-color-scheme: dark) { .ez-md-card { \(nightStyle) } }
    \(MDictService.sectionStyle(root: ".ez-md-card"))
    .ez-md-card .mdict-entry { background-color:\(QueryColors.light.resultHex);color:\(QueryColors.light.textHex);
    filter:var(--mdict-filter,none) }
    """
}

// MARK: - CardCSS

/// A closed subset of CSS. Only emit simple selectors and presentation values;
/// no raw at-rules, escapes, custom properties, resource functions or sibling selectors.
private struct CardCSS {
    // MARK: Internal

    let scope: String

    static func removingResources(_ css: String) -> String {
        guard css.contains(";base64,") else { return css }
        return css.replacing(
            #/data:[a-zA-Z0-9.+-]+\/[a-zA-Z0-9.+-]+;base64,[a-zA-Z0-9+\/=]+/#,
            with: "omitted"
        )
    }

    static func declarations(_ source: String) -> String {
        source.split(separator: ";").compactMap { item -> String? in
            guard let colon = item.firstIndex(of: ":") else { return nil }
            let key = item[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = item[item.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard properties.contains(key), value.utf8.count <= 1024 else { return nil }
            // Passive cards cannot run dictionary scripts to reveal collapsed definitions.
            if key == "display", value.wholeMatch(of: #/(?i)none(?:\s*!\s*important)?/#) != nil {
                return nil
            }
            if key == "content" {
                guard !value.contains(where: \.isNewline),
                      value.wholeMatch(of: #/("[^"\\<>&;\[\]]*"|'[^'\\<>&;\[\]]*')/#) != nil else { return nil }
            } else if key == "font-family" {
                guard value.wholeMatch(of: #/[\p{L}0-9 ,_'"-]+/#) != nil else { return nil }
                return key + ":" + value.filter { $0 != "\"" && $0 != "'" }
            } else {
                guard value.wholeMatch(of: #/[a-zA-Z0-9%#., !_-]+/#) != nil ||
                    value.wholeMatch(of: #/(rgba?|hsla?)\([0-9.% ,+-]+\)/#) != nil else { return nil }
            }
            return key + ":" + value
        }.joined(separator: ";")
    }

    func rules(_ source: String) -> String {
        var result = ""
        var selector = ""
        var token = ""
        var depth = 0
        var quote: Character?
        var remaining = source[...]
        while let ch = remaining.popFirst() {
            if let delimiter = quote {
                if ch == delimiter { quote = nil }
                token.append(ch)
            } else if ch == "/", remaining.first == "*" {
                remaining.removeFirst()
                guard let end = remaining.range(of: "*/") else { break }
                remaining = remaining[end.upperBound...]
                token.append(" ")
            } else if ch == "'" || ch == "\"" {
                quote = ch
                token.append(ch)
            } else if ch == "{" {
                depth += 1
                selector = depth == 1 ? token : ""
                token = ""
            } else if ch == "}" {
                guard depth > 0 else { break }
                depth -= 1
                if depth == 0, !selector.isEmpty {
                    let selectors = selector.split(separator: ",").compactMap(scoped)
                    let style = Self.declarations(token)
                    if !selectors.isEmpty, !style.isEmpty {
                        result += selectors.joined(separator: ",") + "{" + style + "}"
                    }
                }
                token = ""
            } else if ch == ";", depth == 0 {
                token = ""
            } else {
                token.append(ch)
            }
        }
        return result
    }

    // MARK: Private

    private static let properties: Set<String> = [
        "color", "background-color", "background", "font-size", "font-family", "font-style", "font-weight",
        "text-align", "text-decoration", "text-indent", "line-height", "vertical-align", "letter-spacing",
        "white-space", "word-break", "overflow-wrap", "display", "content", "list-style-type",
        "padding", "padding-top", "padding-bottom", "padding-left", "padding-right",
        "margin", "margin-top", "margin-bottom", "margin-left", "margin-right",
        "border", "border-color", "border-style", "border-radius", "border-width", "border-top",
        "border-bottom", "border-left", "border-right", "height", "width", "max-width",
    ]

    private func scoped(_ text: Substring) -> String? {
        var selector = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let root = ".ez-md-card .\(scope) .mdict-entry"
        guard selector.utf8.count <= 256 else { return nil }
        var combinator = " "
        for prefix in ["html", "body", ":root"] where selector.hasPrefix(prefix) {
            let suffix = selector.dropFirst(prefix.count)
            guard let first = suffix.first else { return root }
            guard first.isWhitespace || first == ">" else { continue }
            selector = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
            if selector.hasPrefix(">") {
                combinator = " > "
                selector = selector.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }
        guard selector
            .wholeMatch(
                of: #/[a-zA-Z0-9_.*#-][a-zA-Z0-9_.*#> \t-]*(?:::{0,1}(?:before|after|first-child|last-child))?/#
            ) !=
            nil
        else { return nil }
        return root + combinator + selector.replacingOccurrences(of: "#", with: "#\(scope)-")
    }
}
