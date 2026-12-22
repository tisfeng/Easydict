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
        guard let path = Bundle.main.path(forResource: AppLanguage.current.rawValue, ofType: "lproj"),
              let bundle = Bundle(path: path) else {
            return .main
        }
        return bundle
    }

    /// Resolve outside SwiftUI using the interface language, even for cached resources.
    static func localizedString(
        _ resource: LocalizedStringResource,
        language: AppLanguage = .current
    )
        -> String {
        var resource = resource
        resource.locale = language.locale
        return String(localized: resource)
    }
}
