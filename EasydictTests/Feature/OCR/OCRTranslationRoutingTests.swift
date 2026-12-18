//
//  OCRTranslationRoutingTests.swift
//  EasydictTests
//
//  Copyright © 2026 izual. All rights reserved.
//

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

    @Test("Toggling Chinese variants invalidates a pending request only when it can change the target")
    func chineseVariantToggleInvalidation() {
        func preferences(_ target: Language, _ pair: [Language], _ enabled: Bool) -> OCRTranslationLanguagePreferences {
            .current(target: target, preferredLanguages: pair, treatsChineseVariantsAsSameLanguage: enabled)
        }
        let chineseEnglish: [Language] = [.simplifiedChinese, .english]

        // Automatic target: the toggle changes Traditional Chinese routing, so a pending request becomes stale.
        #expect(preferences(.auto, chineseEnglish, false) != preferences(.auto, chineseEnglish, true))
        // Manual target: the target stays Japanese either way, so the request is kept.
        #expect(preferences(.japanese, chineseEnglish, false) == preferences(.japanese, chineseEnglish, true))
        // Pairs the toggle cannot affect keep the request too.
        #expect(preferences(.auto, [.english, .french], false) == preferences(.auto, [.english, .french], true))
        // Changing the preferred languages still invalidates, as before.
        #expect(preferences(.japanese, chineseEnglish, false) != preferences(.japanese, [.english, .french], false))
    }

    @Test("The Chinese-variant toggle is shown only for pairs it can affect")
    func chineseVariantToggleVisibility() {
        func canTreat(_ first: Language, _ second: Language) -> Bool {
            EZLanguageManager.shared().canTreatChineseVariantsAsSameLanguage(
                withFirstLanguage: first,
                secondLanguage: second
            )
        }
        #expect(canTreat(.simplifiedChinese, .english))
        #expect(canTreat(.traditionalChinese, .japanese))
        #expect(!canTreat(.english, .french))
        #expect(!canTreat(.english, .simplifiedChinese))
        #expect(!canTreat(.simplifiedChinese, .traditionalChinese))
        #expect(!canTreat(.traditionalChinese, .simplifiedChinese))
    }
}
