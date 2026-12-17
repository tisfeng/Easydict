//
//  OCRTranslationRoutingTests.swift
//  EasydictTests
//
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
@testable import Easydict
import Testing

/// Checks routing decisions without sending a request or installing test credentials.
@Suite("Combined OCR service identity", .tags(.unit))
struct OCRTranslationRoutingTests {
    @Test("Two views of the same configured service agree")
    func sameConfiguration() {
        let first = DeepSeekService()
        let second = DeepSeekService()
        #expect(first.canCombineOCR(with: second) == first.supportsOCRAndTranslation())
        let codex = CodexService()
        #expect(codex.canCombineOCR(with: CodexService()) == codex.supportsOCRAndTranslation())
    }

    @MainActor
    @Test("Explicit dictionary or sentence modes retain their existing text-query paths")
    func specializedQueryModes() {
        let service = DeepSeekService()
        service.queryType = .sentence
        #expect(!service.supportsOCRAndTranslation())
        service.queryType = .dictionary
        #expect(!service.supportsOCRAndTranslation())
    }

    @MainActor
    @Test("User input transformations retain the normal text-translation path")
    func transformedInput() async {
        let service = DeepSeekService()
        service.queryType = .translation
        let model = QueryModel()
        await Task.yield()
        model.inputText = "A source paragraph with deliberately retained trailing whitespace.  "
        #expect(model.queryText != model.inputText)
        #expect(!service.canReuseOCRTranslation(for: model))
    }

    @Test("Different providers or configured instances never merge")
    func distinctConfiguration() {
        let first = DeepSeekService()
        let other = DeepSeekService()
        other.uuid = "unconfigured-identity-test"
        #expect(!first.canCombineOCR(with: other))
        #expect(!first.canCombineOCR(with: CodexService()))
        #expect(!first.canCombineOCR(with: AppleService.shared))
        #expect(!AppleService.shared.supportsOCRAndTranslation())
    }

    @Test("Toggling Chinese variants as one language invalidates a pending request's preferences")
    func chineseVariantToggleInvalidates() {
        let original = Defaults[.treatChineseVariantsAsSameLanguage]
        defer { Defaults[.treatChineseVariantsAsSameLanguage] = original }

        Defaults[.treatChineseVariantsAsSameLanguage] = false
        let captured = OCRTranslationLanguagePreferences.current
        #expect(OCRTranslationLanguagePreferences.current == captured)

        Defaults[.treatChineseVariantsAsSameLanguage] = true
        #expect(OCRTranslationLanguagePreferences.current != captured)
    }

    @Test("The Chinese-variant toggle is shown only for pairs it can affect")
    func chineseVariantToggleVisibility() {
        #expect(TranslationTab.canTreatChineseVariantsAsSameLanguage(first: .simplifiedChinese, second: .english))
        #expect(TranslationTab.canTreatChineseVariantsAsSameLanguage(first: .traditionalChinese, second: .japanese))
        #expect(!TranslationTab.canTreatChineseVariantsAsSameLanguage(first: .english, second: .french))
        #expect(!TranslationTab.canTreatChineseVariantsAsSameLanguage(first: .english, second: .simplifiedChinese))
        #expect(!TranslationTab.canTreatChineseVariantsAsSameLanguage(
            first: .simplifiedChinese,
            second: .traditionalChinese
        ))
        #expect(!TranslationTab.canTreatChineseVariantsAsSameLanguage(
            first: .traditionalChinese,
            second: .simplifiedChinese
        ))
    }
}
