//
//  AppLanguage.swift
//  Easydict
//
//  Created by choykarl on 2024/3/3.
//  Copyright © 2024 izual. All rights reserved.
//

import SwiftUI

// MARK: - AppLanguage

/// The interface language is independent of translation preferences.
enum AppLanguage: String, CaseIterable {
    case english = "en"
    case simplifiedChinese = "zh-Hans"
    case traditionalChinese = "zh-Hant"
    case japanese = "ja"
    case korean = "ko"
    case french = "fr"
    case spanish = "es"
    case brazilianPortuguese = "pt-BR"
    case italian = "it"
    case german = "de"
    case russian = "ru"
    case slovak = "sk"
    case urdu = "ur"
    case turkish = "tr"
    case thai = "th"

    // MARK: Internal

    static let preferenceKey = "LanguagePreferenceLocalKey"

    static var current: Self {
        UserDefaults.standard.string(forKey: preferenceKey).flatMap(Self.init(rawValue:))
            ?? Locale.current.languageType ?? .english
    }

    var name: String {
        switch self {
        case .english:
            "English"
        case .simplifiedChinese:
            "简体中文"
        case .traditionalChinese:
            "繁體中文"
        case .japanese:
            "日本語"
        case .korean:
            "한국어"
        case .french:
            "Français"
        case .spanish:
            "Español"
        case .brazilianPortuguese:
            "Português (Brasil)"
        case .italian:
            "Italiano"
        case .german:
            "Deutsch"
        case .russian:
            "Русский"
        case .slovak:
            "Slovenčina"
        case .urdu:
            "اردو"
        case .turkish:
            "Türkçe"
        case .thai:
            "ภาษาไทย"
        }
    }

    var locale: Locale { Locale(identifier: rawValue) }

    var layoutDirection: LayoutDirection {
        locale.language.characterDirection == .rightToLeft ? .rightToLeft : .leftToRight
    }
}

extension Locale {
    var languageType: AppLanguage? {
        guard let code = language.languageCode?.identifier else { return nil }
        if code == "zh", let script = language.script?.identifier {
            return AppLanguage(rawValue: "zh-\(script)")
        }
        if code == "pt", language.region?.identifier == "BR" {
            return .brazilianPortuguese
        }
        return AppLanguage(rawValue: code)
    }
}
