//
//  LanguagePreferences.swift
//  Easydict
//
//  Created by tisfeng on 2022/11/30.
//  Copyright © 2022 izual. All rights reserved.
//

import Foundation
import NaturalLanguage

// MARK: - LanguagePreferences

enum LanguagePreferences {
    // MARK: Internal

    static let system: [Language] = {
        // Ignore the old per-application override when choosing translation languages.
        UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        return resolveSystemLanguages(Locale.preferredLanguages)
    }()

    static let systemPair: [Language] = {
        let first = system.first ?? .english
        let second = system.dropFirst().first ?? .english
        return [first, second == first ? fallback(for: first) : second]
    }()

    static var userPair: [Language] {
        [MyConfiguration.shared.firstLanguage, MyConfiguration.shared.secondLanguage]
    }

    static var preferred: [Language] {
        (userPair + system).reduce(into: []) { result, language in
            if !result.contains(language) { result.append(language) }
        }
    }

    static func target(for source: Language) -> Language {
        target(
            for: source,
            pair: userPair,
            treatsChineseVariantsAsSameLanguage: MyConfiguration.shared.treatChineseVariantsAsSameLanguage
        )
    }

    static func target(
        for source: Language, pair: [Language], treatsChineseVariantsAsSameLanguage: Bool
    )
        -> Language {
        let sources = languagesTreatedAsFirst(
            pair: pair,
            treatsChineseVariantsAsSameLanguage: treatsChineseVariantsAsSameLanguage
        )
        let target = sources.contains(source) ? pair[1] : pair[0]
        return target == source ? fallback(for: source) : target
    }

    /// Source languages translated into the second language. This is the first language itself, or both Simplified and
    /// Traditional Chinese when the user treats them as the same language and the pair allows it.
    static func languagesTreatedAsFirst(
        pair: [Language], treatsChineseVariantsAsSameLanguage: Bool
    )
        -> [Language] {
        treatsChineseVariantsAsSameLanguage && canTreatChineseVariantsAsSameLanguage(pair: pair)
            ? [.simplifiedChinese, .traditionalChinese] : [pair[0]]
    }

    /// Whether treating Chinese variants as the same language can change routing for this first/second pair: the first
    /// is Simplified or Traditional Chinese and the second is neither.
    static func canTreatChineseVariantsAsSameLanguage(pair: [Language]) -> Bool {
        Language.onlyChineseVariants([pair[0]]) && !Language.onlyChineseVariants([pair[1]])
    }

    static func resolveSystemLanguages(_ identifiers: [String]) -> [Language] {
        var languages: [Language] = []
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

    // MARK: Private

    private static func fallback(for source: Language) -> Language {
        source == .english ? .simplifiedChinese : .english
    }
}
