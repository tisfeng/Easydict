//
//  LanguagePreferencesTests.swift
//  EasydictTests
//
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
@testable import Easydict
import Foundation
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

    @Test("Existing raw and JSON preferences survive repeated launches and explicit exclusion clearing")
    func storedLanguageIdentifiers() throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let first = Defaults.Key<TranslationLanguage>(
            "EZConfiguration_kFirstLanguageKey",
            default: .auto,
            suite: defaults
        )
        let excluded = Defaults.Key<Set<TranslationLanguage>>(
            "EZConfiguration_kAutoShowQueryIconExcludedLanguagesKey", default: [], suite: defaults
        )
        defaults.set(#""Traditional-Chinese""#, forKey: first.name)
        defaults.set(#""English""#, forKey: "EZConfiguration_kAutoShowQueryIconExcludedLanguageKey")
        LanguagePreferences.migrate(in: defaults, domain: domain)
        #expect(Defaults[first] == .traditionalChinese)
        #expect(Defaults[excluded] == [.english])

        defaults.set(["French", #""Japanese""#, "unknown"], forKey: excluded.name)
        LanguagePreferences.migrate(in: defaults, domain: domain)
        #expect(Defaults[excluded] == [.french, .japanese])
        #expect(defaults.stringArray(forKey: excluded.name) == ["French", "Japanese", "unknown"])
        Defaults[excluded] = []
        LanguagePreferences.migrate(in: defaults, domain: domain)
        #expect(Defaults[excluded].isEmpty)
        #expect(defaults.string(forKey: first.name) == "Traditional-Chinese")
    }

    @Test("Editing a saved list preserves legacy records with unrecognized language identifiers")
    func savedRecords() throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let json = """
        {"id":"125D5D8C-5D78-47F4-A5E7-D4DC7E0A8AB7","queryText":"hello","queryFromLanguage":"English",
         "queryToLanguage":"unknown-provider-code","translatedResult":"你好","timestamp":12345}
        """
        for name in ["EZConfiguration_kFavorites", "EZConfiguration_kQueryHistory"] {
            let key = Defaults.Key<[QueryRecord]>(name, default: [], suite: defaults)
            defaults.set([json], forKey: name)
            Defaults[key].append(QueryRecord(queryText: "test", queryFromLanguage: .auto, queryToLanguage: .japanese))
            let records = Defaults[key]
            #expect(records.count == 2)
            let record = try #require(records.first)
            #expect(record.queryFromLanguage == .english)
            #expect(record.queryToLanguageID == "unknown-provider-code")
            #expect(record.translatedResult == "你好")
            let saved = try #require(defaults.stringArray(forKey: name)?.first)
            let fields = try #require(JSONSerialization.jsonObject(with: Data(saved.utf8)) as? [String: Any])
            #expect(fields["queryToLanguage"] as? String == "unknown-provider-code")
        }
    }
}
