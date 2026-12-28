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
        let first = AppConfiguration.shared.firstLanguage
        let second = AppConfiguration.shared.secondLanguage
        return second == .auto ? [first] : [first, second]
    }

    static var common: [TranslationLanguage] {
        Defaults[.commonLanguages] ?? defaultCommon
    }

    static var defaultCommon: [TranslationLanguage] {
        uniqueLanguages(userPair + [
            .english, .simplifiedChinese, .traditionalChinese, .japanese, .korean, .french, .german, .spanish,
        ])
    }

    static var preferred: [TranslationLanguage] {
        uniqueLanguages(userPair + system)
    }

    static func remainingLanguages(
        excluding languages: [TranslationLanguage],
        locale: Locale
    )
        -> [TranslationLanguage] {
        TranslationLanguage.allCases
            .filter { $0 != .auto && !languages.contains($0) }
            .map { (language: $0, name: $0.localizedName(in: locale)) }
            .sorted { $0.name.compare($1.name, options: .caseInsensitive, locale: locale) == .orderedAscending }
            .map(\.language)
    }

    static func target(for source: TranslationLanguage) -> TranslationLanguage {
        let pair = userPair
        // Without a second language, keep the first even when it matches the source.
        guard pair.count > 1 else { return pair[0] }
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

    // MARK: Private

    private static func uniqueLanguages(_ languages: [TranslationLanguage]) -> [TranslationLanguage] {
        var seen = Set<TranslationLanguage>()
        return languages.filter { seen.insert($0).inserted }
    }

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
