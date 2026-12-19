//
//  LanguageExtensions.swift
//  Easydict
//
//  Created by 戴藏龙 on 2024/1/13.
//  Copyright © 2024 izual. All rights reserved.
//

import Defaults
import Foundation

// MARK: - Language + Defaults.Serializable

extension Language: Defaults.Serializable {}

// MARK: - Language + Codable

extension Language: Codable {
    /// Creates a language value from a decoded raw string.
    /// - Parameter decoder: The decoder to read from.
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let rawValue = try container.decode(String.self)
        self = Language(rawValue: rawValue)
    }

    /// Encodes the language as its raw string value.
    /// - Parameter encoder: The encoder to write to.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// MARK: - Language + CaseIterable

extension Language: CaseIterable {
    public static let allCases: [Language] = EZLanguageModel.allLanguagesDict().sortedKeys().map { rawValue in
        Language(rawValue: rawValue as! String)
    }

    public static let allAvailableOptions: [Language] = allCases.filter { language in
        language != .auto && language != .classicalChinese
    }

    /// Resolve a BCP-47 tag against supported regional, script and base language codes.
    public static func language(fromCode code: String) -> Language {
        if let exact = languagesByCode[code] {
            return exact
        }

        let tag = Locale.Language(identifier: code)
        guard let base = tag.languageCode?.identifier else { return .auto }

        // Preserve regional variants such as pt-BR before falling back to pt.
        if let region = tag.region?.identifier, let language = languagesByCode["\(base)-\(region)"] {
            return language
        }
        // Foundation infers a likely script from the region when the tag omits it.
        if let script = tag.script?.identifier, let language = languagesByCode["\(base)-\(script)"] {
            return language
        }
        return languagesByCode[base] ?? .auto
    }

    private static let languagesByCode = Dictionary(uniqueKeysWithValues: allCases.map { ($0.code, $0) })
}

// MARK: - Language + CustomStringConvertible

extension Language: CustomStringConvertible {
    public var description: String {
        "\(localizedName)(\(code))"
    }
}

extension Language {
    public var model: EZLanguageModel {
        EZLanguageModel.allLanguagesDict().object(forKey: rawValue as NSString) as! EZLanguageModel
    }

    public var chineseName: String {
        model.chineseName
    }

    public var englishName: String {
        model.englishName.rawValue
    }

    public var nativeName: String {
        model.nativeName
    }

    public var flagEmoji: String {
        model.flagEmoji
    }

    public var voiceLocaleIdentifier: String {
        model.voiceLocaleIdentifier
    }

    public var localizedName: String {
        if I18nHelper.shared.isSimplifiedChineseLocalize {
            chineseName
        } else {
            if self == .auto {
                "Auto"
            } else {
                englishName
            }
        }
    }

    /// BCP-47 language code: en, zh-Hans, zh-Hans, equal to Apple's NLLanguage.
    public var code: String {
        model.code
    }

    public var localeLanguage: Locale.Language {
        .init(identifier: code)
    }

    /// Is kind of Chinese language, means it is simplifiedChinese, traditionalChinese or classicalChinese.
    var isChinese: Bool {
        [.simplifiedChinese, .traditionalChinese, .classicalChinese].contains(self)
    }

    var isEnglish: Bool {
        self == .english
    }

    var requiresWordSpacing: Bool {
        EZLanguageManager.shared().isLanguageWordsNeedSpace(self)
    }
}

// MARK: - Language + MMOrderedDictionary

extension [Language: String] {
    /// Convert Language dict to MMOrderedDictionary
    func toMMOrderedDictionary() -> MMOrderedDictionary {
        let orderedDict = MMOrderedDictionary()
        for (key, value) in self {
            orderedDict.setObject(value as NSString, forKey: key.rawValue as NSString)
        }
        return orderedDict
    }
}

extension [Language] {
    /// Contains Chinese language,
    func containsChinese() -> Bool {
        contains { $0.isChinese }
    }

    /// Convert Language array to MMOrderedDictionary, dict value is the same as key
    func toMMOrderedDictionary() -> MMOrderedDictionary {
        let orderedDict = MMOrderedDictionary()
        for language in self {
            orderedDict.setObject(language.rawValue as NSString, forKey: language.rawValue as NSString)
        }
        return orderedDict
    }

    var formattedDescription: String {
        map { $0.localizedName }.joined(separator: ", ")
    }
}
