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
    case slovak = "sk"
    case japanese = "ja"
    case spanish = "es"
    case urdu = "ur"
    case turkish = "tr"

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
        case .slovak:
            "Slovak"
        case .japanese:
            "日本語"
        case .spanish:
            "Español"
        case .urdu:
            "اردو"
        case .turkish:
            "Türkçe"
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
        return AppLanguage(rawValue: code)
    }
}
