//
//  LanguagePreferences.swift
//  Easydict
//
//  Created by tisfeng on 2022/11/30.
//  Copyright © 2022 izual. All rights reserved.
//

import Defaults
import Foundation
import NaturalLanguage

// MARK: - LanguagePreferences

enum LanguagePreferences {
    // MARK: Internal

    static let system: [TranslationLanguage] = {
        // Ignore the old per-application override when choosing translation languages.
        UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        return resolveSystemLanguages(Locale.preferredLanguages)
    }()

    static let systemPair: [TranslationLanguage] = {
        let first = system.first ?? .english
        let second = system.dropFirst().first ?? .english
        return [first, second == first ? fallback(for: first) : second]
    }()

    static var userPair: [TranslationLanguage] {
        [MyConfiguration.shared.firstLanguage, MyConfiguration.shared.secondLanguage]
    }

    static var preferred: [TranslationLanguage] {
        (userPair + system).reduce(into: []) { result, language in
            if !result.contains(language) { result.append(language) }
        }
    }

    static func target(for source: TranslationLanguage) -> TranslationLanguage {
        let pair = userPair
        let target = source == pair[0] ? pair[1] : pair[0]
        return target == source ? fallback(for: source) : target
    }

    static func resolveSystemLanguages(_ identifiers: [String]) -> [TranslationLanguage] {
        var languages: [TranslationLanguage] = []
        for identifier in identifiers {
            let parts = Locale.Language.Components(identifier: identifier)
            guard let code = parts.languageCode?.identifier else { continue }
            let tag = [code, parts.script?.identifier].compactMap { $0 }.joined(separator: "-")
            var language = AppleLanguageMapper.shared.languageEnum(from: NLLanguage(rawValue: tag))
            if language == .auto, code == "zh" {
                language = .simplifiedChinese
            }
            if language != .auto, !languages.contains(language) {
                languages.append(language)
            }
        }
        return languages
    }

    /// Normalize earlier Codable strings before Defaults registers or reads language settings.
    static func migrate(in defaults: UserDefaults, domain: String) {
        guard let saved = defaults.persistentDomain(forName: domain) else { return }

        func identifier(_ value: String) -> String {
            guard value.first == "\"" else { return value }
            return (try? JSONDecoder().decode(TranslationLanguage.self, from: Data(value.utf8)))?.rawValue ?? value
        }

        let legacyKey = "EZConfiguration_kAutoShowQueryIconExcludedLanguageKey"
        let keys = [
            Defaults.Keys.queryFromLanguage.name, Defaults.Keys.queryToLanguage.name,
            Defaults.Keys.firstLanguage.name, Defaults.Keys.secondLanguage.name, legacyKey,
        ]
        for key in keys {
            guard let old = saved[key] as? String else { continue }
            let new = identifier(old)
            if new != old { defaults.set(new, forKey: key) }
        }

        let key = Defaults.Keys.autoShowQueryIconExcludedLanguages.name
        if let values = saved[key] as? [String] {
            let normalized = values.map(identifier)
            if normalized != values { defaults.set(normalized, forKey: key) }
        } else if saved[key] == nil, let old = saved[legacyKey] as? String,
                  let language = TranslationLanguage(rawValue: identifier(old)),
                  TranslationLanguage.allAvailableOptions.contains(language) {
            // An explicitly empty list must not resurrect a legacy exclusion.
            defaults.set([language.rawValue], forKey: key)
        }
    }

    // MARK: Private

    private static func fallback(for source: TranslationLanguage) -> TranslationLanguage {
        source == .english ? .simplifiedChinese : .english
    }
}
