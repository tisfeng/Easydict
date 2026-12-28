//
//  AnkiFieldMappingTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

@Suite("Anki field mappings")
struct AnkiFieldMappingTests {
    @Test("Legacy mappings recover a token without replacing a saved template")
    func legacyMappings() throws {
        let data = Data("""
        [
            {"ankiField":"Pronunciation","fieldRawValue":"phonetic"},
            {"ankiField":"Back","fieldRawValue":"full_result","template":"{Word}: {Definition}"},
            {"ankiField":"Extra","fieldRawValue":"retired"}
        ]
        """.utf8)
        let mappings = try JSONDecoder().decode([AnkiFieldMapping].self, from: data)
        #expect(mappings.map(\.template) == ["{Phonetic}", "{Word}: {Definition}", "{FullResult}"])
        let encoded = try JSONEncoder().encode(mappings)
        #expect(try JSONDecoder().decode([AnkiFieldMapping].self, from: encoded) == mappings)
    }

    @Test("Refreshing model fields replaces defaults but preserves edited templates and field names")
    func refreshPolicy() {
        let config = AnkiMappingConfig(fields: ["Term", "Answer"], front: "Front", back: "Back")
        var mappings = AnkiFieldMapping.defaultMappings(ankiFields: ["Term", "Answer"])
        #expect(config.shouldReplace(AnkiFieldMapping.defaultMappings()))
        #expect(config.shouldReplace(mappings))
        mappings[1].insertToken(.phonetic)
        #expect(mappings[1].template == "{FullResult}\n{Phonetic}")
        #expect(!config.shouldReplace(mappings))
        mappings[1].template = "{FullResult}"
        mappings[1].ankiField = "Custom"
        #expect(!config.shouldReplace(mappings))
    }

    @Test("An empty mapping uses fetched model fields before legacy names, without overriding custom rows")
    func missingMappings() {
        let config = AnkiMappingConfig(fields: [" ", " Word ", "Meaning"], front: "Front", back: "Back")
        let result = QueryResult()
        result.queryText = "apple"
        result.translatedResults = ["苹果"]
        let mappings = config.resolved([])
        let fields = AnkiTemplateRenderer.renderedFields(from: result, mappings: mappings)
        #expect(fields == ["Word": "apple", "Meaning": "苹果"])

        let custom = [AnkiFieldMapping(ankiField: "Expression", variable: .word)]
        #expect(config.resolved(custom) == custom)
    }
}
