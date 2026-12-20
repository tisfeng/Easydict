//
//  Language.swift
//  Easydict
//
//  Created by 戴藏龙 on 2024/1/13.
//  Copyright © 2024 izual. All rights reserved.
//

import Defaults
import Foundation

// MARK: - Language

/// Stable identifiers for language preferences, records and provider-specific language codes.
public struct Language: RawRepresentable, Hashable, Sendable {
    // MARK: Lifecycle

    public init(rawValue: String) { self.rawValue = rawValue }

    // MARK: Public

    public static let auto = Self(rawValue: "auto")
    public static let simplifiedChinese = Self(rawValue: "Simplified-Chinese")
    public static let traditionalChinese = Self(rawValue: "Traditional-Chinese")
    public static let classicalChinese = Self(rawValue: "Classical-Chinese")
    public static let english = Self(rawValue: "English")
    public static let japanese = Self(rawValue: "Japanese")
    public static let korean = Self(rawValue: "Korean")
    public static let french = Self(rawValue: "French")
    public static let spanish = Self(rawValue: "Spanish")
    public static let catalan = Self(rawValue: "Catalan")
    public static let portuguese = Self(rawValue: "Portuguese")
    public static let brazilianPortuguese = Self(rawValue: "Brazilian-Portuguese")
    public static let italian = Self(rawValue: "Italian")
    public static let german = Self(rawValue: "German")
    public static let russian = Self(rawValue: "Russian")
    public static let arabic = Self(rawValue: "Arabic")
    public static let swedish = Self(rawValue: "Swedish")
    public static let romanian = Self(rawValue: "Romanian")
    public static let thai = Self(rawValue: "Thai")
    public static let slovak = Self(rawValue: "Slovak")
    public static let dutch = Self(rawValue: "Dutch")
    public static let hungarian = Self(rawValue: "Hungarian")
    public static let greek = Self(rawValue: "Greek")
    public static let danish = Self(rawValue: "Danish")
    public static let finnish = Self(rawValue: "Finnish")
    public static let polish = Self(rawValue: "Polish")
    public static let czech = Self(rawValue: "Czech")
    public static let turkish = Self(rawValue: "Turkish")
    public static let lithuanian = Self(rawValue: "Lithuanian")
    public static let latvian = Self(rawValue: "Latvian")
    public static let ukrainian = Self(rawValue: "Ukrainian")
    public static let bulgarian = Self(rawValue: "Bulgarian")
    public static let indonesian = Self(rawValue: "Indonesian")
    public static let malay = Self(rawValue: "Malay")
    public static let slovenian = Self(rawValue: "Slovenian")
    public static let estonian = Self(rawValue: "Estonian")
    public static let vietnamese = Self(rawValue: "Vietnamese")
    public static let persian = Self(rawValue: "Persian")
    public static let hindi = Self(rawValue: "Hindi")
    public static let telugu = Self(rawValue: "Telugu")
    public static let tamil = Self(rawValue: "Tamil")
    public static let urdu = Self(rawValue: "Urdu")
    public static let filipino = Self(rawValue: "Filipino")
    public static let khmer = Self(rawValue: "Khmer")
    public static let lao = Self(rawValue: "Lao")
    public static let bengali = Self(rawValue: "Bengali")
    public static let burmese = Self(rawValue: "Burmese")
    public static let norwegian = Self(rawValue: "Norwegian")
    public static let serbian = Self(rawValue: "Serbian")
    public static let croatian = Self(rawValue: "Croatian")
    public static let mongolian = Self(rawValue: "Mongolian")
    public static let hebrew = Self(rawValue: "Hebrew")
    public static let georgian = Self(rawValue: "Georgian")
    public static let uyghur = Self(rawValue: "Uyghur")
    public static let unsupported = Self(rawValue: "unsupported")

    public let rawValue: String
}

// MARK: Defaults.Serializable

extension Language: Defaults.Serializable {
    // Current preferences store JSON strings. Older language keys may contain the bare identifier.
    public static let bridge = PreferenceBridge()

    public struct PreferenceBridge: Defaults.Bridge {
        public typealias Value = Language
        public typealias Serializable = String

        public func serialize(_ value: Language?) -> String? {
            guard let value, let data = try? JSONEncoder().encode(value) else { return nil }
            return String(data: data, encoding: .utf8)
        }

        public func deserialize(_ object: String?) -> Language? {
            guard let object else { return nil }
            if let language = try? JSONDecoder().decode(Language.self, from: Data(object.utf8)) {
                return language
            }
            return Language.allCases.first { $0.rawValue == object }
        }
    }
}

// MARK: Codable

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

// MARK: CaseIterable

extension Language: CaseIterable {
    public static let allCases = LanguageMetadata.ordered.map(\.language)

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

// MARK: CustomStringConvertible

extension Language: CustomStringConvertible {
    public var description: String {
        "\(localizedName)(\(code))"
    }
}

extension Language {
    private var model: LanguageMetadata {
        LanguageMetadata.byLanguage[self] ?? LanguageMetadata(self, rawValue, rawValue, "", "und", "")
    }

    public var chineseName: String {
        model.chineseName
    }

    public var englishName: String {
        rawValue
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
        switch self {
        case .burmese, .classicalChinese, .japanese, .khmer, .korean, .lao, .simplifiedChinese, .thai,
             .traditionalChinese:
            false
        default:
            true
        }
    }

    var nameWithFlag: String { "\(flagEmoji) \(localizedName)" }

    func isShortWord(_ word: String) -> Bool {
        // Preserve NSString length thresholds, including for composed characters.
        !word.isEmpty && word.utf16.count <= (requiresWordSpacing ? String.englishWordMaxLength : 7)
    }

    static func onlyChineseVariants(_ languages: [Language]) -> Bool {
        languages.allSatisfy { $0 == .simplifiedChinese || $0 == .traditionalChinese }
    }
}

extension [Language] {
    /// Contains Chinese language,
    func containsChinese() -> Bool {
        contains { $0.isChinese }
    }

    var formattedDescription: String {
        map { $0.localizedName }.joined(separator: ", ")
    }
}
