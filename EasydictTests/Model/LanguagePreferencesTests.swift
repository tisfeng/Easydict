//
//  LanguagePreferencesTests.swift
//  EasydictTests
//
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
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

    @Test("Language preferences read both historical formats and retain the JSON representation on write")
    func storedLanguageIdentifiers() throws {
        let language = try #require(Language.bridge.deserialize("Traditional-Chinese"))
        #expect(language == .traditionalChinese)
        let stored = try #require(Language.bridge.serialize(language))
        #expect(stored == #""Traditional-Chinese""#)
        #expect(Language.bridge.deserialize(stored) == language)
        #expect(Language.bridge.deserialize(#""unknown-provider-code""#)?.rawValue == "unknown-provider-code")
        #expect(Language.bridge.deserialize("{") == nil)
    }

    @Test("Chinese variants share the second-language target only when enabled and the pair allows it", arguments: [
        // Off: the other Chinese script is translated into the first language, as before.
        (Language.traditionalChinese, [Language.simplifiedChinese, .english], false, Language.simplifiedChinese),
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
    func chineseVariantTarget(source: Language, pair: [Language], enabled: Bool, expected: Language) {
        #expect(LanguagePreferences.target(
            for: source, pair: pair, treatsChineseVariantsAsSameLanguage: enabled
        ) == expected)
    }

    @Test("The Chinese-variant toggle is shown only for pairs it can affect", arguments: [
        ([Language.simplifiedChinese, .english], true),
        ([.traditionalChinese, .japanese], true),
        ([.english, .french], false),
        ([.english, .simplifiedChinese], false),
        ([.simplifiedChinese, .traditionalChinese], false),
        ([.traditionalChinese, .simplifiedChinese], false),
    ])
    func chineseVariantToggleVisibility(pair: [Language], visible: Bool) {
        #expect(LanguagePreferences.canTreatChineseVariantsAsSameLanguage(pair: pair) == visible)
    }
}
