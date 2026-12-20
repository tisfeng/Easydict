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
}
