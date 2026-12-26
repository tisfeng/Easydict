//
//  AnkiTemplateRenderer.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - AnkiVariablePreview

/// Represents one available Easydict variable and the value extracted from a
/// query result. Settings uses this for previewing what each template token
/// expands to before a note is sent to Anki.
struct AnkiVariablePreview: Identifiable {
    let field: AnkiVariable
    let value: String

    var id: String { field.rawValue }
}

// MARK: - AnkiFieldPreview

/// Represents the rendered output for one Anki field mapping. It mirrors the
/// payload sent to Anki Connect so the settings preview can show the final
/// field values without creating a card.
struct AnkiFieldPreview: Identifiable {
    // MARK: Lifecycle

    init(id: UUID, ankiField: String, template: String, value: String) {
        self.id = id
        self.ankiField = ankiField
        self.template = template
        self.value = value
        self.displayText = AnkiPreview.displayText(fromHTML: value)
    }

    // MARK: Internal

    let id: UUID
    let ankiField: String
    let template: String
    let value: String
    let displayText: String
}

// MARK: - AnkiTemplateRenderer

/// Extracts Easydict result values and renders Anki field templates.
/// Both card submission and settings preview use this type so users see the
/// same text that will be written to Anki.
enum AnkiTemplateRenderer {
    // MARK: Internal

    static func hasNoteContent(_ result: QueryResult) -> Bool {
        if result.htmlString?.trim().nonEmpty != nil || result.copiedText?.trim().nonEmpty != nil {
            return true
        }
        return result.translatedText?.trim().nonEmpty != nil || wordResultText(from: result.dictionaryEntry) != nil
            || dictionaryText(from: result) != nil
    }

    static func renderedFields(
        from result: QueryResult,
        mappings: [AnkiFieldMapping]
    )
        -> [String: String] {
        let values = fieldValues(from: result)
        let htmlFields = htmlFields(for: result)
        var fields: [String: String] = [:]

        for mapping in mappings {
            fields[mapping.ankiField.trim()] = render(mapping.template, values: values, htmlFields: htmlFields)
        }

        return fields
    }

    static func preview(from result: QueryResult, mappings: [AnkiFieldMapping]) -> AnkiPreview {
        let values = fieldValues(from: result)
        let htmlFields = htmlFields(for: result)
        let variables = AnkiVariable.allCases.map { field in
            let value = values[field] ?? ""
            return AnkiVariablePreview(
                field: field,
                value: htmlFields.contains(field) ? AnkiPreview.displayText(fromHTML: value) : value
            )
        }
        let fields = mappings.map { mapping in
            AnkiFieldPreview(
                id: mapping.id,
                ankiField: mapping.ankiField.trim(),
                template: mapping.template,
                value: render(mapping.template, values: values, htmlFields: htmlFields)
            )
        }
        return AnkiPreview(values: variables, fields: fields)
    }

    // MARK: Private

    private static let tokenRegex = try! NSRegularExpression(pattern: "\\{([^{}]+)\\}")

    private static func fieldValues(from result: QueryResult) -> [AnkiVariable: String] {
        let html = dictionaryHTML(from: result)
        return [
            .word: frontText(from: result),
            .fullResult: backText(from: result, html: html),
            .phonetic: phoneticText(from: result.dictionaryEntry) ?? "",
            .definition: definitionText(from: result.dictionaryEntry) ?? "",
            .translation: result.translatedText?.trim() ?? "",
            .dictionaryText: dictionaryText(from: result) ?? "",
            .dictionaryHTML: html ?? "",
            .exchange: exchangeText(from: result.dictionaryEntry) ?? "",
            .related: relatedText(from: result.dictionaryEntry) ?? "",
            .etymology: result.dictionaryEntry?.etymology?.trim() ?? "",
        ]
    }

    private static func render(
        _ template: String,
        values: [AnkiVariable: String],
        htmlFields: Set<AnkiVariable>
    )
        -> String {
        let source = template as NSString
        let matches = tokenRegex.matches(in: template, range: NSRange(location: 0, length: source.length))
        var rendered = ""
        var cursor = 0

        for match in matches {
            rendered += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let tokenName = source.substring(with: match.range(at: 1))
            guard let field = AnkiVariable.allCases.first(where: {
                $0.tokenName.caseInsensitiveCompare(tokenName) == .orderedSame
            }) else {
                rendered += source.substring(with: match.range)
                cursor = NSMaxRange(match.range)
                continue
            }

            let value = values[field] ?? ""
            rendered += htmlFields.contains(field) ? value : escapeHTML(value)
            cursor = NSMaxRange(match.range)
        }

        rendered += source.substring(from: cursor)
        return rendered.trim()
    }

    private static func frontText(from result: QueryResult) -> String {
        result.queryText.trim().isEmpty ? result.queryModel.queryText : result.queryText.trim()
    }

    private static func backText(from result: QueryResult, html: String?) -> String {
        if prefersRenderedDictionaryHTML(result) {
            let textContent = wordResultText(from: result.dictionaryEntry)
                .map(escapeHTML)
            return ([textContent, html]
                .compactMap { $0?.trim().nonEmpty })
                .joined(separator: "<br><br>")
        }

        let candidates = [
            wordResultText(from: result.dictionaryEntry),
            result.translatedText,
            result.copiedText,
            dictionaryText(from: result),
        ]

        return uniqueText(candidates).joined(separator: "\n\n")
    }

    private static func dictionaryText(from result: QueryResult) -> String? {
        if result.serviceTypeWithUniqueIdentifier == ServiceType.mDict.rawValue {
            return result.copiedText?.trim().nonEmpty
        }

        let innerText = result.innerTexts?.joined(separator: "\n\n")
        let entryHTML = result.htmlStrings?.joined(separator: "\n\n")
        let renderedHTML = result.htmlString

        return firstNonEmpty([innerText, entryHTML, renderedHTML])
    }

    private static func dictionaryHTML(from result: QueryResult) -> String? {
        if prefersRenderedDictionaryHTML(result) {
            let html = firstNonEmpty([
                result.htmlString,
                result.htmlStrings?.joined(separator: "\n\n"),
            ])
            guard result.serviceTypeWithUniqueIdentifier == ServiceType.mDict.rawValue else { return html }
            return html.map(MDictMarkup.exportFragment)?.nonEmpty
        }

        return firstNonEmpty([
            result.htmlStrings?.joined(separator: "\n\n"),
            result.htmlString,
        ])
    }

    private static func prefersRenderedDictionaryHTML(_ result: QueryResult) -> Bool {
        result.serviceTypeWithUniqueIdentifier == ServiceType.appleDictionary.rawValue ||
            result.serviceTypeWithUniqueIdentifier == ServiceType.mDict.rawValue
    }

    private static func wordResultText(from wordResult: DictionaryEntry?) -> String? {
        guard let wordResult else { return nil }

        let candidates = [
            phoneticText(from: wordResult),
            definitionText(from: wordResult),
            exchangeText(from: wordResult),
            wordResult.etymology?.trim(),
            relatedText(from: wordResult),
        ]

        return joinedText(candidates)
    }

    private static func phoneticText(from wordResult: DictionaryEntry?) -> String? {
        guard let phonetics = wordResult?.phonetics else { return nil }

        let values = phonetics.compactMap { phonetic -> String? in
            guard let value = phonetic.value?.trim(), !value.isEmpty else { return nil }
            let name = phonetic.name?.trim() ?? ""
            return name.isEmpty ? "/\(value)/" : "\(name) /\(value)/"
        }

        return joinedText(values)
    }

    private static func definitionText(from wordResult: DictionaryEntry?) -> String? {
        guard let wordResult else { return nil }

        var lines = partLines(from: wordResult.parts)
        if let simpleWords = wordResult.simpleWords {
            lines.append(contentsOf: simpleWords.compactMap { simpleWord in
                let word = simpleWord.word.trim()
                let means = simpleWord.means?.joined(separator: "; ").trim() ?? ""
                guard !word.isEmpty || !means.isEmpty else { return nil }

                let part = simpleWord.part?.trim() ?? ""
                let prefix = [word, part].filter { !$0.isEmpty }.joined(separator: " ")
                return prefix.isEmpty ? means : "\(prefix): \(means)"
            })
        }

        return joinedText(lines)
    }

    private static func exchangeText(from wordResult: DictionaryEntry?) -> String? {
        guard let exchanges = wordResult?.exchanges else { return nil }

        let lines = exchanges.compactMap { exchange -> String? in
            let words = exchange.words
                .map { $0.trim() }
                .filter { !$0.isEmpty }
                .joined(separator: ", ")
            guard !words.isEmpty else { return nil }

            let name = exchange.name.trim()
            return name.isEmpty ? words : "\(name): \(words)"
        }

        return joinedText(lines)
    }

    private static func relatedText(from wordResult: DictionaryEntry?) -> String? {
        guard let wordResult else { return nil }

        let lines = partLines(from: wordResult.synonyms, title: String(localized: "query.dictionary.synonyms"))
            + partLines(from: wordResult.antonyms, title: String(localized: "query.dictionary.antonyms"))
            + partLines(from: wordResult.collocation, title: String(localized: "query.dictionary.collocation"))
        return joinedText(lines)
    }

    private static func partLines(from parts: [WordPart]?, title: String? = nil) -> [String] {
        guard let parts else { return [] }

        var lines = parts.flatMap { part in
            part.means.compactMap { mean -> String? in
                let value = mean.trim()
                guard !value.isEmpty else { return nil }

                let label = part.part?.trim() ?? ""
                return label.isEmpty ? value : "\(label) \(value)"
            }
        }

        if !lines.isEmpty, let title {
            lines.insert(title, at: 0)
        }

        return lines
    }

    private static func joinedText(_ candidates: [String?]) -> String? {
        let text = candidates
            .compactMap { $0?.trim() }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        return text.isEmpty ? nil : text
    }

    private static func firstNonEmpty(_ candidates: [String?]) -> String? {
        candidates
            .compactMap { $0?.trim() }
            .first { !$0.isEmpty }
    }

    private static func uniqueText(_ candidates: [String?]) -> [String] {
        var seen = Set<String>()
        var values: [String] = []

        for candidate in candidates {
            guard let value = candidate?.trim(), !value.isEmpty else { continue }
            let normalized = value.replacingOccurrences(of: "\r\n", with: "\n")
            guard seen.insert(normalized).inserted else { continue }
            values.append(value)
        }

        return values
    }

    private static func htmlFields(for result: QueryResult) -> Set<AnkiVariable> {
        var fields: Set<AnkiVariable> = [.dictionaryHTML]
        if prefersRenderedDictionaryHTML(result) {
            fields.insert(.fullResult)
        }
        return fields
    }

    private static func escapeHTML(_ text: String) -> String {
        let escaped = text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
        return escaped
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n", with: "<br>")
    }
}

// MARK: - String

extension String {
    fileprivate var nonEmpty: String? {
        isEmpty ? nil : self
    }
}
