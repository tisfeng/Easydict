//
//  LanguagePreferencesTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Testing

@Suite("Language preferences", .tags(.unit))
struct LanguagePreferencesTests {
    @Test("Locale identifiers preserve Chinese scripts, skip unknown languages and deduplicate by language")
    func languageIdentifiers() {
        let system = LanguagePreferences.resolveSystemLanguages([
            "zh-Hant-HK", "en_CA", "en-US", "und", "zh-CN", "zh-Hans-CN", "fr-CA", "zh-Hant-TW",
        ])
        #expect(system == [.traditionalChinese, .english, .simplifiedChinese, .french])
    }

    @Test("Chinese variants share the second-language target only when enabled and the pair allows it", arguments: [
        // Off: the other Chinese script is translated into the first language, as before.
        (
            TranslationLanguage.traditionalChinese, [TranslationLanguage.simplifiedChinese, .english], false,
            TranslationLanguage.simplifiedChinese
        ),
        (.simplifiedChinese, [.simplifiedChinese, .english], false, .english),
        // On: both scripts go to the second language; everything else still goes to the first.
        (.traditionalChinese, [.simplifiedChinese, .english], true, .english),
        (.simplifiedChinese, [.simplifiedChinese, .english], true, .english),
        (.simplifiedChinese, [.traditionalChinese, .japanese], true, .japanese),
        (.english, [.simplifiedChinese, .english], true, .simplifiedChinese),
        (.classicalChinese, [.simplifiedChinese, .english], true, .simplifiedChinese),
        // On, but the pair cannot use it.
        (.traditionalChinese, [.simplifiedChinese, .traditionalChinese], true, .simplifiedChinese),
        (.traditionalChinese, [.english, .simplifiedChinese], true, .english),
        // Identical languages keep the existing fallback.
        (.english, [.english, .english], true, .simplifiedChinese),
    ])
    func chineseVariantTarget(
        source: TranslationLanguage, pair: [TranslationLanguage], enabled: Bool, expected: TranslationLanguage
    ) {
        #expect(LanguagePreferences.target(
            for: source, pair: pair, treatsChineseVariantsAsSameLanguage: enabled
        ) == expected)
    }

    @Test("The Chinese-variant toggle is shown only for pairs it can affect", arguments: [
        ([TranslationLanguage.simplifiedChinese, .english], true),
        ([.traditionalChinese, .japanese], true),
        ([.english, .french], false),
        ([.english, .simplifiedChinese], false),
        ([.simplifiedChinese, .traditionalChinese], false),
        ([.traditionalChinese, .simplifiedChinese], false),
    ])
    func chineseVariantToggleVisibility(pair: [TranslationLanguage], visible: Bool) {
        #expect(LanguagePreferences.canTreatChineseVariantsAsSameLanguage(pair: pair) == visible)
    }
}
