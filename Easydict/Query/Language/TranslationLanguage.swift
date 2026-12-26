//
//  TranslationLanguage.swift
//  Easydict
//
//  Created by 戴藏龙 on 2024/1/13.
//  Copyright © 2024 izual. All rights reserved.
//

import Defaults
import Foundation

// MARK: - TranslationLanguage

/// Raw values are persisted identifiers. Declaration order defines menu and service precedence.
public enum TranslationLanguage: String, CaseIterable, Codable, Sendable {
    case auto
    case simplifiedChinese = "Simplified-Chinese"
    case traditionalChinese = "Traditional-Chinese"
    case classicalChinese = "Classical-Chinese"
    case english = "English"
    case japanese = "Japanese"
    case korean = "Korean"
    case french = "French"
    case spanish = "Spanish"
    case catalan = "Catalan"
    case portuguese = "Portuguese"
    case brazilianPortuguese = "Brazilian-Portuguese"
    case italian = "Italian"
    case german = "German"
    case russian = "Russian"
    case arabic = "Arabic"
    case swedish = "Swedish"
    case romanian = "Romanian"
    case thai = "Thai"
    case slovak = "Slovak"
    case dutch = "Dutch"
    case hungarian = "Hungarian"
    case greek = "Greek"
    case danish = "Danish"
    case finnish = "Finnish"
    case polish = "Polish"
    case czech = "Czech"
    case turkish = "Turkish"
    case lithuanian = "Lithuanian"
    case latvian = "Latvian"
    case ukrainian = "Ukrainian"
    case bulgarian = "Bulgarian"
    case indonesian = "Indonesian"
    case malay = "Malay"
    case slovenian = "Slovenian"
    case estonian = "Estonian"
    case vietnamese = "Vietnamese"
    case persian = "Persian"
    case hindi = "Hindi"
    case telugu = "Telugu"
    case tamil = "Tamil"
    case urdu = "Urdu"
    case filipino = "Filipino"
    case khmer = "Khmer"
    case lao = "Lao"
    case bengali = "Bengali"
    case burmese = "Burmese"
    case norwegian = "Norwegian"
    case serbian = "Serbian"
    case croatian = "Croatian"
    case mongolian = "Mongolian"
    case hebrew = "Hebrew"
    case georgian = "Georgian"
    case uyghur = "Uyghur"

    // MARK: Public

    public static let allAvailableOptions = allCases.filter { $0 != .auto && $0 != .classicalChinese }

    public var code: String { metadata.code }
    public var flagEmoji: String { metadata.flag }
    public var localeLanguage: Locale.Language { .init(identifier: code) }

    public var localizedName: String { localizedName(in: AppLanguage.current.locale) }

    public static func language(fromCode code: String) -> Self {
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

    // MARK: Internal

    func localizedName(in locale: Locale) -> String {
        switch self {
        case .auto:
            String(localized: LocalizedStringResource("language.auto_detect", locale: locale))
        case .classicalChinese:
            String(localized: LocalizedStringResource("language.classical_chinese", locale: locale))
        default:
            locale.localizedString(forIdentifier: code) ?? rawValue
        }
    }

    // MARK: Private

    private static let languagesByCode = Dictionary(uniqueKeysWithValues: allCases.map { ($0.code, $0) })

    private var metadata: (code: String, flag: String) {
        switch self {
        case .auto: ("und", "🌐")
        case .simplifiedChinese: ("zh-Hans", "🇨🇳")
        case .traditionalChinese: ("zh-Hant", "🇭🇰")
        case .classicalChinese: ("lzh", "📜")
        case .english: ("en", "🇬🇧")
        case .japanese: ("ja", "🇯🇵")
        case .korean: ("ko", "🇰🇷")
        case .french: ("fr", "🇫🇷")
        case .spanish: ("es", "🇪🇸")
        case .catalan: ("ca", "🇪🇸")
        case .portuguese: ("pt", "🇵🇹")
        case .brazilianPortuguese: ("pt-BR", "🇧🇷")
        case .italian: ("it", "🇮🇹")
        case .german: ("de", "🇩🇪")
        case .russian: ("ru", "🇷🇺")
        case .arabic: ("ar", "🇸🇦")
        case .swedish: ("sv", "🇸🇪")
        case .romanian: ("ro", "🇷🇴")
        case .thai: ("th", "🇹🇭")
        case .slovak: ("sk", "🇸🇰")
        case .dutch: ("nl", "🇳🇱")
        case .hungarian: ("hu", "🇭🇺")
        case .greek: ("el", "🇬🇷")
        case .danish: ("da", "🇩🇰")
        case .finnish: ("fi", "🇫🇮")
        case .polish: ("pl", "🇵🇱")
        case .czech: ("cs", "🇨🇿")
        case .turkish: ("tr", "🇹🇷")
        case .lithuanian: ("lt", "🇱🇹")
        case .latvian: ("lv", "🇱🇻")
        case .ukrainian: ("uk", "🇺🇦")
        case .bulgarian: ("bg", "🇧🇬")
        case .indonesian: ("id", "🇮🇩")
        case .malay: ("ms", "🇲🇾")
        case .slovenian: ("sl", "🇸🇮")
        case .estonian: ("et", "🇪🇪")
        case .vietnamese: ("vi", "🇻🇳")
        case .persian: ("fa", "🇮🇷")
        case .hindi: ("hi", "🇮🇳")
        case .telugu: ("te", "🇮🇳")
        case .tamil: ("ta", "🇮🇳")
        case .urdu: ("ur", "🇮🇳")
        case .filipino: ("fil", "🇵🇭")
        case .khmer: ("km", "🇰🇭")
        case .lao: ("lo", "🇱🇦")
        case .bengali: ("bn", "🇧🇩")
        case .burmese: ("my", "🇲🇲")
        case .norwegian: ("nb", "🇳🇴")
        case .serbian: ("sr-Cyrl", "🇷🇸")
        case .croatian: ("hr", "🇭🇷")
        case .mongolian: ("mn-Mong", "🇲🇳")
        case .hebrew: ("he", "🇮🇱")
        case .georgian: ("ka", "🇬🇪")
        case .uyghur: ("ug", "🇨🇳")
        }
    }
}

// MARK: Defaults.Serializable

extension TranslationLanguage: Defaults.Serializable {}

// MARK: CustomStringConvertible

extension TranslationLanguage: CustomStringConvertible {
    public var description: String {
        "\(localizedName)(\(code))"
    }
}

extension TranslationLanguage {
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

    func isShortWord(_ word: String) -> Bool {
        // Preserve NSString length thresholds, including for composed characters.
        !word.isEmpty && word.utf16.count <= (requiresWordSpacing ? String.englishWordMaxLength : 7)
    }

    static func onlyChineseVariants(_ languages: [TranslationLanguage]) -> Bool {
        languages.allSatisfy { $0 == .simplifiedChinese || $0 == .traditionalChinese }
    }
}

extension [TranslationLanguage] {
    /// Contains Chinese language,
    func containsChinese() -> Bool {
        contains { $0.isChinese }
    }

    var formattedDescription: String {
        map { $0.localizedName }.joined(separator: ", ")
    }
}
