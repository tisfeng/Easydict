//
//  AnkiFieldMapping.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
import Foundation

// MARK: - AnkiVariable

/// Describes a piece of Easydict result data that can be mapped to an Anki
/// note field. Keeping these options explicit lets the settings UI expose
/// focused choices without tying Anki cards to one fixed Front/Back layout.
enum AnkiVariable: String, CaseIterable, Codable, Defaults.Serializable, Identifiable {
    case word
    case fullResult = "full_result"
    case phonetic
    case definition
    case translation
    case dictionaryText = "dictionary_text"
    case dictionaryHTML = "dictionary_html"
    case exchange
    case related
    case etymology

    // MARK: Internal

    var id: String { rawValue }

    var localizedTitle: LocalizedStringResource {
        switch self {
        case .word:
            "anki.easydict_field.word"
        case .fullResult:
            "anki.easydict_field.full_result"
        case .phonetic:
            "anki.easydict_field.phonetic"
        case .definition:
            "anki.easydict_field.definition"
        case .translation:
            "anki.easydict_field.translation"
        case .dictionaryText:
            "anki.easydict_field.dictionary_text"
        case .dictionaryHTML:
            "anki.easydict_field.dictionary_html"
        case .exchange:
            "anki.easydict_field.exchange"
        case .related:
            "anki.easydict_field.related"
        case .etymology:
            "anki.easydict_field.etymology"
        }
    }

    var tokenName: String {
        switch self {
        case .word:
            return "Word"
        case .fullResult:
            return "FullResult"
        case .phonetic:
            return "Phonetic"
        case .definition:
            return "Definition"
        case .translation:
            return "Translation"
        case .dictionaryText:
            return "DictionaryText"
        case .dictionaryHTML:
            return "DictionaryHTML"
        case .exchange:
            return "Exchange"
        case .related:
            return "Related"
        case .etymology:
            return "Etymology"
        }
    }

    var templateToken: String {
        "{\(tokenName)}"
    }
}

// MARK: - AnkiFieldMapping

/// Stores one mapping from an Anki note field to an Easydict template.
/// The stable id keeps SwiftUI rows editable while the raw value preserves
/// compatibility with older single-field mapping settings.
struct AnkiFieldMapping: Codable, Defaults.Serializable, Equatable, Identifiable {
    // MARK: Lifecycle

    init(id: UUID = UUID(), ankiField: String, variable: AnkiVariable) {
        self.id = id
        self.ankiField = ankiField
        self.fieldRawValue = variable.rawValue
        self.template = variable.templateToken
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.ankiField = try container.decodeIfPresent(String.self, forKey: .ankiField) ?? ""
        self.fieldRawValue = try container
            .decodeIfPresent(String.self, forKey: .fieldRawValue) ?? AnkiVariable.fullResult.rawValue

        if let savedTemplate = try container.decodeIfPresent(String.self, forKey: .template) {
            self.template = savedTemplate
        } else {
            let field = AnkiVariable(rawValue: fieldRawValue) ?? .fullResult
            self.template = field.templateToken
        }
    }

    // MARK: Internal

    let id: UUID
    var ankiField: String
    var fieldRawValue: String
    var template: String

    static func defaultMappings(
        ankiFields: [String] = [],
        frontFallback: String = "Front",
        backFallback: String = "Back"
    )
        -> [AnkiFieldMapping] {
        let fields = ankiFields
            .map { $0.trim() }
            .filter { !$0.isEmpty }

        if let front = fields.first {
            var mappings = [
                AnkiFieldMapping(ankiField: front, variable: .word),
            ]
            if let back = fields.dropFirst().first {
                mappings.append(AnkiFieldMapping(ankiField: back, variable: .fullResult))
            }
            return mappings
        }

        let front = frontFallback.trim()
        let back = backFallback.trim()

        return [
            AnkiFieldMapping(ankiField: front.isEmpty ? "Front" : front, variable: .word),
            AnkiFieldMapping(ankiField: back.isEmpty ? "Back" : back, variable: .fullResult),
        ]
    }

    mutating func insertToken(_ variable: AnkiVariable) {
        let token = variable.templateToken
        if template.trim().isEmpty {
            template = token
        } else if template.hasSuffix("\n") || template.hasSuffix(" ") {
            template += token
        } else {
            template += "\n\(token)"
        }
    }

    // MARK: Fileprivate

    /// Defaults are regenerated with new row IDs. Compare only their editable contents.
    fileprivate func matches(_ other: Self) -> Bool {
        ankiField.trim() == other.ankiField.trim() &&
            fieldRawValue == other.fieldRawValue &&
            template.trim() == other.template.trim()
    }

    // MARK: Private

    /// Persists the current template while still decoding earlier mappings
    /// that only stored a single Easydict field value.
    private enum CodingKeys: String, CodingKey {
        case id
        case ankiField
        case fieldRawValue
        case template
    }
}

// MARK: - AnkiMappingConfig

/// Resolves mappings against the most recently fetched model fields and legacy field names.
struct AnkiMappingConfig {
    let fields: [String]
    let front: String
    let back: String

    var defaults: [AnkiFieldMapping] {
        AnkiFieldMapping.defaultMappings(ankiFields: fields, frontFallback: front, backFallback: back)
    }

    func resolved(_ mappings: [AnkiFieldMapping]) -> [AnkiFieldMapping] {
        mappings.isEmpty ? defaults : mappings
    }

    /// Compare with both sets of defaults before replacing the cached model fields.
    func shouldReplace(_ mappings: [AnkiFieldMapping]) -> Bool {
        if mappings.isEmpty { return true }
        let fallback = AnkiFieldMapping.defaultMappings(frontFallback: front, backFallback: back)
        return mappings.elementsEqual(fallback) { $0.matches($1) } ||
            mappings.elementsEqual(defaults) { $0.matches($1) }
    }

    func options(including current: String) -> [String] {
        let candidates = fields.isEmpty ? [front, back] : fields
        var seen = Set<String>()
        return (candidates + [current]).compactMap { field in
            let value = field.trim()
            guard !value.isEmpty, seen.insert(value).inserted else { return nil }
            return value
        }
    }

    func nextMapping(after mappings: [AnkiFieldMapping]) -> AnkiFieldMapping {
        let usedFields = Set(mappings.map { $0.ankiField.trim() })
        let target = options(including: "").first { !usedFields.contains($0) } ?? ""
        let usedVariables = Set(mappings.map(\.fieldRawValue))
        let candidates: [AnkiVariable] = [
            .phonetic, .definition, .translation, .dictionaryText, .exchange,
            .related, .etymology, .dictionaryHTML, .fullResult,
        ]
        let variable = candidates.first { !usedVariables.contains($0.rawValue) } ?? .fullResult
        return AnkiFieldMapping(ankiField: target, variable: variable)
    }
}
