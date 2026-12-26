//
//  MDictMarkup.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

/// Visits original source ranges once. Replacements are never interpreted as new markup.
enum MDictMarkup {
    // MARK: Internal

    struct Element {
        // MARK: Internal

        let name: String
        let closing: Bool
        let original: Substring
        let attributes: Substring
        let body: Substring?

        var isActiveStylesheet: Bool {
            guard name == "link", let rel = self["rel"] else { return false }
            let tokens = rel.lowercased().split { $0 == "\r\n" || " \t\n\r\u{C}".contains($0) }
            return tokens.contains("stylesheet") && !tokens.contains("alternate")
        }

        var inlineScriptAttributes: String {
            attributes.replacing(Self.attribute) { match in
                ["src", "nonce"].contains(match.1.lowercased()) ? "" : String(match.0)
            }.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func replacingBody(with value: String) -> String {
            guard let body else { return String(original) }
            return String(original[..<body.startIndex]) + value + original[body.endIndex...]
        }

        subscript(name: String) -> String? {
            for match in attributes.matches(of: Self.attribute) where match.1.lowercased() == name {
                return String(match.2 ?? match.3 ?? match.4 ?? "")
            }
            return nil
        }

        /// Preserve the spelling and quoting of unchanged attributes, including boolean flags.
        func rewritingAttributes(_ transform: (String, String) -> String?) -> String {
            let updated = attributes.replacing(Self.attribute) { match -> String in
                guard let value = match.2 ?? match.3 ?? match.4,
                      let replacement = transform(match.1.lowercased(), String(value)),
                      replacement != value else { return String(match.0) }
                let quoted: String
                if match.3 != nil {
                    quoted = replacement.replacingOccurrences(of: "'", with: "&#39;")
                } else {
                    let safe = replacement.replacingOccurrences(of: "\"", with: "&quot;")
                    quoted = match.4 == nil ? safe : "\"" + safe + "\""
                }
                return match.0[..<value.startIndex] + quoted + match.0[value.endIndex...]
            }
            return String(original[..<attributes.startIndex]) + updated + original[attributes.endIndex...]
        }

        // MARK: Private

        private static let attribute = #/\s+([^\s"'=<>/]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>]+)))?/#
    }

    static func rewrite(_ html: String, transform: (Element) -> String?) -> String {
        visit(html, export: false, transform: transform)
    }

    /// Export formatting and text only. Never copy a page script, URL, style or event attribute.
    static func exportFragment(_ html: String) -> String {
        visit(html, export: true) { element in
            // Card readers need the definition immediately, even without interactive disclosure.
            if element.name == "details" { return element.closing ? "</div>" : "<div>" }
            if element.name == "summary" { return element.closing ? "</strong><br>" : "<strong>" }
            let name = element.name
            guard formatting.contains(name) else { return "" }
            return element.closing ? "</\(name)>" : "<\(name)>"
        }.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Private

    private static let formatting: Set<String> = [
        "div", "span", "p", "br", "hr", "em", "strong", "i", "b", "u", "s", "small", "sup", "sub",
        "ol", "ul", "li", "dl", "dt", "dd", "h1", "h2", "h3", "h4", "h5", "h6", "blockquote", "pre",
        "code", "table", "thead", "tbody", "tr", "th", "td", "ruby", "rt", "rp",
    ]

    // Keep quoted > inside tags. Consume raw text together with its opening and closing tags.
    private static let pattern: NSRegularExpression = {
        let attrs = #"(?:[^>"']++|"[^"]*"|'[^']*')*"#
        return try! NSRegularExpression(pattern:
            #"(?is)<!--.*?(?:-->|\z)|<!doctype\b[^>]*>|"# +
                #"<(script|style|textarea|title|noscript)(?=[\s>])(\#(attrs))>(.*?)(?:</\1\s*>|\z)|"# +
                #"<(/?)([a-z][\w:-]*)(\#(attrs))>"#)
    }()

    private static func visit(_ html: String, export: Bool, transform: (Element) -> String?) -> String {
        var result = ""
        var templateDepth = 0
        var cursor = html.startIndex
        func appendText(_ text: Substring) {
            if !export {
                result += text
            } else if templateDepth == 0 {
                result += text.replacingOccurrences(of: "<", with: "&lt;")
            }
        }
        for match in pattern.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let range = Range(match.range, in: html) else { continue }
            appendText(html[cursor ..< range.lowerBound])
            cursor = range.upperBound
            let original = html[range]
            let raw = match.range(at: 1).location != NSNotFound
            let fallback = export ? "" : original
            guard let name = Range(match.range(at: raw ? 1 : 5), in: html),
                  let attributes = Range(match.range(at: raw ? 2 : 6), in: html) else {
                result += fallback
                continue
            }
            let tag = html[name].lowercased()
            let closing = !raw && match.range(at: 4).length > 0
            // Only templates hide an entire subtree. Head metadata is filtered by tag,
            // since HTML allows the head end tag to be omitted before body content.
            if tag == "template" {
                templateDepth = max(0, templateDepth + (closing ? -1 : 1))
            }
            guard tag != "template", templateDepth == 0 else {
                result += fallback
                continue
            }
            let element = Element(
                name: tag,
                closing: closing,
                original: original,
                attributes: html[attributes],
                body: Range(match.range(at: 3), in: html).map { html[$0] }
            )
            result += transform(element) ?? String(fallback)
        }
        appendText(html[cursor...])
        return result
    }
}
