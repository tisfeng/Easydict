//
//  I18nHelper.swift
//  Easydict
//
//  Created by choykarl on 2024/3/4.
//  Copyright © 2024 izual. All rights reserved.
//

import SwiftUI

// MARK: - I18nHelper

class I18nHelper {
    static let languagePreferenceChangedNotification = "LanguagePreferenceChangedNotification"
    static let shared = I18nHelper()

    var localizedBundle: Bundle {
        // zh-Hans.lproj, zh-Hant.lproj, en.lproj, en-CA.lproj
        guard let path = Bundle.main.path(forResource: localizeCode, ofType: "lproj"),
              let bundle = Bundle(path: path) else {
            return .main
        }
        return bundle
    }

    var localizeCode: String {
        if let code = UserDefaults.standard.string(forKey: languagePreferenceLocalKey),
           LanguageState.LanguageType(rawValue: code) != nil {
            return code
        }

        if let localLanguageType = Locale.current.languageType {
            return localLanguageType.rawValue
        }

        return LanguageState.LanguageType.english.rawValue
    }

    var languageType: LanguageState.LanguageType {
        LanguageState.LanguageType(rawValue: localizeCode) ?? .english
    }

    var isSimplifiedChineseLocalize: Bool {
        localizeCode == LanguageState.LanguageType.simplifiedChinese.rawValue
    }

    /// Resolve outside SwiftUI using the interface language, even for cached resources.
    static func localizedString(
        _ resource: LocalizedStringResource,
        language: LanguageState.LanguageType = shared.languageType
    )
        -> String {
        var resource = resource
        resource.locale = Locale(identifier: language.rawValue)
        return String(localized: resource)
    }
}
