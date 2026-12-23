//
//  MDictMarkup.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

/// Visits original source ranges once. Replacements are never interpreted as new markup.
enum MDictMarkup {
    // MARK: Internal

    struct Element {
        let name: String
        let closing: Bool
        let original: Substring
        let attributes: Substring
        let body: Substring?

        func replacingBody(with value: String) -> String {
            guard let body else { return String(original) }
            return String(original[..<body.startIndex]) + value + original[body.endIndex...]
        }

        func replacingAttributes(with value: String) -> String {
            String(original[..<attributes.startIndex]) + value + original[attributes.endIndex...]
        }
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
                #"<(script|style|textarea|title)(?=[\s>])(\#(attrs))>(.*?)(?:</\1\s*>|\z)|"# +
                #"<(/?)([a-z][\w:-]*)(\#(attrs))>"#)
    }()

    private static func visit(_ html: String, export: Bool, transform: (Element) -> String?) -> String {
        var result = ""
        var depth = 0
        var cursor = html.startIndex
        func appendText(_ text: Substring) {
            if !export {
                result += text
            } else if depth == 0 {
                result += text.replacingOccurrences(of: "<", with: "&lt;")
            }
        }
        for match in pattern.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let range = Range(match.range, in: html) else { continue }
            appendText(html[cursor ..< range.lowerBound])
            cursor = range.upperBound
            let original = html[range]
            let raw = match.range(at: 1).location != NSNotFound
            guard let name = Range(match.range(at: raw ? 1 : 5), in: html),
                  let attributes = Range(match.range(at: raw ? 2 : 6), in: html) else {
                if !export { result += original }
                continue
            }
            let tag = html[name].lowercased()
            let closing = !raw && match.range(at: 4).length > 0
            if tag == "template" || (export && tag == "head") {
                depth = max(0, depth + (closing ? -1 : 1))
                if !export { result += original }
            } else if depth == 0 {
                let body = Range(match.range(at: 3), in: html).map { html[$0] }
                let element = Element(
                    name: tag,
                    closing: closing,
                    original: original,
                    attributes: html[attributes],
                    body: body
                )
                if let replacement = transform(element) {
                    result += replacement
                } else if !export {
                    result += original
                }
            } else if !export {
                result += original
            }
        }
        appendText(html[cursor...])
        return result
    }
}
