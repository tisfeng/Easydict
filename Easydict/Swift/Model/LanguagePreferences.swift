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
        let pair = userPair
        let target = source == pair[0] ? pair[1] : pair[0]
        return target == source ? fallback(for: source) : target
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

// MARK: - LanguageMenuBridge

// Only the legacy AppKit language menus and word result still require these selectors.
@objc(EZLanguageManager)
@objcMembers
final class LanguageMenuBridge: NSObject {
    static let shared = LanguageMenuBridge()

    var allLanguages: [Language] { Language.allCases }

    func showingLanguageName(_ language: Language) -> String { language.localizedName }
    func showingLanguageNameWithFlag(_ language: Language) -> String { language.nameWithFlag }
    func languageFlagEmoji(_ language: Language?) -> String? { language?.flagEmoji }
    func isShortWordLength(_ word: String, language: Language) -> Bool { language.isShortWord(word) }
}
