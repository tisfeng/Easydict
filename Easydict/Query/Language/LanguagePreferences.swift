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
        [AppConfiguration.shared.firstLanguage, AppConfiguration.shared.secondLanguage]
    }

    static var preferred: [TranslationLanguage] {
        (userPair + system).reduce(into: []) { result, language in
            if !result.contains(language) { result.append(language) }
        }
    }

    static func target(for source: TranslationLanguage) -> TranslationLanguage {
        target(
            for: source,
            pair: userPair,
            treatsChineseVariantsAsSameLanguage: AppConfiguration.shared.treatChineseVariantsAsSameLanguage
        )
    }

    static func target(
        for source: TranslationLanguage, pair: [TranslationLanguage], treatsChineseVariantsAsSameLanguage: Bool
    )
        -> TranslationLanguage {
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
        pair: [TranslationLanguage], treatsChineseVariantsAsSameLanguage: Bool
    )
        -> [TranslationLanguage] {
        treatsChineseVariantsAsSameLanguage && canTreatChineseVariantsAsSameLanguage(pair: pair)
            ? [.simplifiedChinese, .traditionalChinese] : [pair[0]]
    }

    /// Whether treating Chinese variants as the same language can change routing for this first/second pair: the first
    /// is Simplified or Traditional Chinese and the second is neither.
    static func canTreatChineseVariantsAsSameLanguage(pair: [TranslationLanguage]) -> Bool {
        TranslationLanguage.onlyChineseVariants([pair[0]]) && !TranslationLanguage.onlyChineseVariants([pair[1]])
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

    // MARK: Private

    private static func fallback(for source: TranslationLanguage) -> TranslationLanguage {
        source == .english ? .simplifiedChinese : .english
    }
}

// MARK: - LanguageDetectOptimize

enum LanguageDetectOptimize: Int, CaseIterable, Defaults.Serializable, CustomLocalizedStringResourceConvertible {
    case none = 0
    case baidu = 1
    case google = 2

    // MARK: Internal

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .none:
            "setting.general.language.language_detect_optimize.none"
        case .google:
            "setting.general.language.language_detect_optimize.google"
        case .baidu:
            "setting.general.language.language_detect_optimize.baidu"
        }
    }
}

// MARK: - EnglishPronunciation

enum EnglishPronunciation: Int {
    case uk = 1
    case us
}

// MARK: Defaults.Serializable

extension EnglishPronunciation: Defaults.Serializable {}

// MARK: CaseIterable

extension EnglishPronunciation: CaseIterable {
    public static let allCases: [EnglishPronunciation] = [.us, .uk]
}

// MARK: CustomLocalizedStringResourceConvertible

extension EnglishPronunciation: CustomLocalizedStringResourceConvertible {
    public var localizedStringResource: LocalizedStringResource {
        switch self {
        case .uk:
            "setting.general.voice.english_pronunciation.uk"
        case .us:
            "setting.general.voice.english_pronunciation.us"
        }
    }
}
