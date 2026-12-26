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
}
